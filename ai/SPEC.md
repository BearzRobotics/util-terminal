
# util-terminal — Project Specification

**Status:** Proposed  
**Language:** Zig  
**Project family:** BearzRobotics utilities  
**Primary dependency:** util-core  
**Architecture:** Library-first, optional multicall executable and individual executables

---

## 1. Project Overview

`util-terminal` is a library-first collection of terminal-aware utilities and protocol implementations, designed to extend the existing BearzRobotics utility ecosystem.

The project will provide unified utilities for displaying, inspecting, searching, and interacting with media and other content directly inside capable terminal emulators.

The project will implement terminal protocols independently where necessary, rather than depending on a specific terminal emulator's implementation.

Primary compatibility targets include:

- Kitty
- Ghostty
- Other terminals implementing compatible protocols

The project should support as many established terminal protocols and extensions as practical.

### Core principles

1. Library-first design.
2. Reuse `util-core` instead of duplicating existing functionality.
3. Support multiple terminal protocols through unified interfaces.
4. One utility per function, not separate utilities for every protocol.
5. Optional multicall executable and standalone executables.
6. Avoid unnecessary dependencies and external runtime requirements.
7. Terminal capability detection must be based on actual capabilities rather than terminal names alone.
8. Applications should be able to consume the libraries without using the provided command-line utilities.

## 2. Relationship with Existing Projects

`util-terminal` belongs to the same project family as `util-core` and `util-posix`.

It should follow their existing project organization, public API philosophy, build conventions, dependency management, documentation conventions, and executable distribution model.

### util-core integration

`util-core` is the foundational dependency.

Before implementing functionality, determine whether an appropriate implementation already exists in `util-core`.

Reuse existing functionality for:

- String manipulation.
- Filesystem operations.
- Path handling.
- Process management.
- Argument parsing.
- Terminal primitives.
- Error handling.
- Memory management and allocators.
- Other shared functionality.

Do not introduce duplicate implementations simply to avoid depending on `util-core`.

`util-terminal` should add terminal-specific functionality rather than becoming another general-purpose utility library.


### Homebrew PDF library
https://github.com/BearzRobotics/pdf-zig/releases/tag/v0.10.0


### Dependency direction

```text
util-core
    |
    v
util-terminal
    |
    +---- Terminal protocol implementations
    |
    +---- Media handling
    |
    +---- Terminal utilities
    |
    +---- Standalone applications
```

`util-core` must not depend on `util-terminal`.

Other applications should be able to consume `util-terminal` through its public Zig library interface.

## 3. Project Architecture

The project must support two primary usage models.

### 3.1 Library

Applications can import `util-terminal` and use its functionality directly.

Examples include:

- DKDE applications.
- dkde-term.
- dkconsole.
- Other Zig applications.
- Third-party terminal utilities.

The library must not require applications to invoke command-line executables or spawn subprocesses to access its functionality.

### 3.2 Executables

Like `util-core` and `util-posix`, the project should support:

**Multicall executable**

A single executable named `util-terminal`, with functionality exposed through subcommands.

**Individual executables**

Users may choose to build and install individual utilities without installing the multicall executable.

Both distribution models must consume the same underlying library implementations.

## 4. Directory Organization

The following is a proposed starting structure. Adapt naming and organization to match the established conventions in `util-core` and `util-posix`.

```text
util-terminal/
├── ai/
│   ├── AGENTS.md
│   └── SPEC.md
├── docs/
│   ├── decisions/
│   ├── protocols/
│   └── manpages/
├── src/
│   ├── root.zig
│   ├── protocol/
│   │   ├── common/
│   │   ├── apc/
│   │   ├── csi/
│   │   ├── dcs/
│   │   ├── osc/
│   │   ├── graphics/
│   │   ├── keyboard/
│   │   ├── clipboard/
│   │   └── sixel/
│   ├── terminal/
│   │   ├── detection/
│   │   ├── capabilities.zig
│   │   ├── input.zig
│   │   ├── output.zig
│   │   └── session.zig
│   ├── media/
│   │   ├── image/
│   │   ├── video/
│   │   ├── audio/
│   │   └── document/
│   ├── commands/
│   │   ├── image/
│   │   ├── video/
│   │   ├── audio/
│   │   ├── document/
│   │   └── terminal/
│   └── cli/
├── tests/
│   ├── unit/
│   ├── integration/
│   ├── protocols/
│   └── compatibility/
├── build.zig
├── build.zig.zon
├── README.md
└── LICENSE
```

The protocol directory is intentionally broad. Protocol implementations should remain modular and should not be prematurely split into separate packages.

## 5. Command Naming and Organization

Commands should use consistent prefixes to identify their content category.

| Prefix | Category |
|---|---|
| `i` | Images |
| `v` | Video |
| `a` | Audio |
| `p` | Documents and PDFs |
| `t` | Terminal utilities |

Commands should have consistent semantics across categories wherever practical.

### 5.1 Image utilities

| Command | Function |
|---|---|
| `icat` | Display images in the terminal |
| `igrep` | Search and filter image collections |
| `iview` | Interactive image browser |
| `iinfo` | Display image metadata |
| `iconvert` | Convert image formats |
| `iresize` | Resize images |
| `ithumb` | Generate image thumbnails |

`icat` is the primary demonstration application for the graphics protocol implementations.

It must automatically select the most appropriate rendering protocol based on terminal capabilities.

Supported rendering methods should include:

- Kitty Graphics Protocol.
- Sixel.
- iTerm2 Inline Images.
- ANSI/Unicode fallback rendering.

Users should be able to override automatic selection.

Example:

```bash
icat image.png
icat --protocol kitty image.png
icat --protocol sixel image.png
icat --protocol iterm2 image.png
icat --protocol ansi image.png
```

### 5.2 Video utilities

| Command | Function |
|---|---|
| `vplay` | Play video inside a capable terminal |
| `vview` | Browse video collections |
| `vinfo` | Display video metadata |
| `vgrep` | Search and filter video collections |
| `vthumb` | Generate video thumbnails |
| `vconvert` | Convert video formats |

Video rendering should use the best available terminal capabilities.

Where native video rendering is unavailable, investigate frame-based rendering through supported graphics protocols.

Audio playback is optional and should not be a prerequisite for initial video support. When `vplay` plays sound it uses the audio layer in §5.6 and keeps picture and sound in step.

Video decoding and probing use an optional external backend (§5.6.1, decision 0007), not a library linked into the project.

### 5.3 Document utilities

| Command | Function |
|---|---|
| `pcat` | Display documents and PDFs |
| `pview` | Interactive document viewer |
| `pinfo` | Display document metadata |
| `pgrep` | Search document contents |
| `pconvert` | Convert supported document formats |

PDF rendering should support graphical terminal protocols when available, with text-based fallback where appropriate.

### 5.4 Terminal utilities

| Command | Function |
|---|---|
| `detect` | Detect terminal capabilities |
| `test` | Run terminal compatibility tests |
| `unicode` | Search and inspect Unicode characters |
| `themes` | Browse and preview terminal themes |
| `fonts` | Inspect and preview fonts |
| `clipboard` | Access supported clipboard mechanisms |
| `hints` | Select URLs, paths, and other terminal text |

Command names and individual command scopes may be refined during implementation.

### 5.5 Output and input formats

Text is the default; JSON is optional.

- Every command that reports data (metadata, capabilities, test results, search results) prints traditional Unix text by default, one record per line or block where practical, so it works with ordinary pipes (`|`).
- Each such command also offers `--json` (`-j`) to write the same information as JSON, for programs and for shells that pipe structured data (for example the maintainer's `dksh`, whose `|>` passes JSON and whose `|` passes text).
- Commands that read data from other commands should accept JSON input through an explicit option where that is useful, for example a filter that reads the objects another command wrote. JSON input is never guessed from the data: the option must be given.
- Commands with nothing to report (for example `icat`, which only draws) need no JSON mode.
- All commands that describe the same kind of thing share one JSON writer in the library, so their field names agree (for example `media/image/info.zig` `writeJson` for `iinfo` and `igrep`).
- JSON field names are experimental until the first release and are documented in each command's manual page.
- Text output must not let untrusted bytes (file names, terminal replies) inject control sequences; JSON output escapes strings. A `--null` (`-0`) option gives exact names to scripts where file names are listed. The one place that decides what is shown is `src/safe_text.zig`: C0 controls, DEL, C1 controls (U+0080 to U+009F) and bytes that are not valid UTF-8 become `?`, everything else is kept byte for byte. Names that a command prints as its result are exact when standard output is not a terminal; diagnostics on standard error go through `safe_text.warn`, which cleans every string argument.

### 5.6 Audio utilities

| Command | Function |
|---|---|
| `aplay` | Play audio files |
| `ainfo` | Display audio metadata (container, codec, duration, bitrate, sample rate, channels, tags) |
| `agrep` | Search and filter audio collections by metadata and tags |
| `aview` | Interactive audio browser with queue and playback |
| `athumb` | Extract embedded cover art and render it |
| `aconvert` | Convert audio formats |
| `awave` | Draw a waveform or spectrogram in the terminal |

Audio follows the same conventions as the other categories: text output by default, `--json` optional, JSON input through an explicit option, and a clear error with a non-zero exit when a needed backend is missing (§5.5).

Audio is the only category whose output does not go to the terminal. Playback therefore:

- needs no terminal capability, so it works over SSH-less local sessions, in tmux and on a bare console, but it is only audible on the machine where the command runs;
- uses a system audio sink (PipeWire, PulseAudio or ALSA, tried in that order, selectable by option) and reports clearly when none is available;
- must restore the terminal and stop the sink on Ctrl-C and on exit;
- uses the terminal only for the optional display (progress, cover art, waveform), which degrades to plain text without graphics support.

Metadata for common formats (MP3 ID3, FLAC, Ogg Vorbis comments, MP4/M4A atoms, WAV) should be read in pure Zig with the same bounds-checked, no-pointer-chasing rules as image metadata, so `ainfo` and `agrep` work without any backend. Decoding, resampling, conversion and playback use the optional backend.

#### 5.6.1 External media backends

Video and audio decoding, conversion, probing and playback use external programs run as child processes, never linked. This keeps the build free of native dependencies, isolates decoders that parse untrusted input, and keeps their licences separate from this project's.

Backends are chosen per task, in the same spirit as graphics backends (decision 0004), with an explicit `--backend` override:

| Task | Preferred | Alternatives |
|---|---|---|
| Probe and metadata | pure Zig readers for common formats, then `ffprobe` (JSON) | `mediainfo --Output=JSON` |
| Frames and thumbnails | `ffmpeg` | GStreamer |
| Conversion | `ffmpeg` | GStreamer |
| Video playback | built-in frame pipeline (ffmpeg decode, Kitty graphics) | `mpv` with `--vo=kitty`, `sixel` or `tct` |
| Audio playback | ffmpeg decode to PCM, played through vendored `miniaudio` | system sinks (`pw-play`, `paplay`, `aplay`), `mpv --no-video`, `ffplay -nodisp` |

- Audio output uses `miniaudio` (public domain or MIT-0), vendored under `third_party/miniaudio` and built into the project. It only plays PCM: `ffmpeg` runs as a child process, decodes the file to raw PCM on a pipe, and the player feeds it to the device. No decoder runs in our process and `miniaudio` never parses a user's file. It selects PipeWire, PulseAudio or ALSA itself; the system-sink programs above are the fallback when it cannot open a device.
- Every backend is optional. A command that needs one that is missing says what to install and exits non-zero; metadata commands fall back to the pure Zig readers where they exist.
- `mpv` draws on the terminal itself, so it bypasses this project's protocol layer and tmux handling. It is an alternative for playback only, never required, and `vplay` must work without it.
- `detect` reports which backends are available.
- Tools are located through `PATH`, or an explicit option or environment variable.
- Child output is parsed defensively and bounded in size, like any other untrusted input.

## 6. Terminal Protocol Implementations

All protocol implementations must reside under `src/protocol/` initially.

The project must not depend on Kitty, Ghostty, or another terminal emulator's internal implementation.

Implementations should follow their respective published specifications.

### 6.1 Graphics protocols

Initial targets:

- Kitty Graphics Protocol.
- Sixel Graphics.
- iTerm2 Inline Images.

Kitty graphics should receive particular attention because it supports more than basic image transmission.

Relevant functionality includes:

- Image transmission.
- Image placement.
- Image identification.
- Image deletion.
- Image cropping.
- Image positioning.
- Multiple image placements.
- Image animation.
- Chunked transmission.
- Supported compression methods.

The implementation should expose these capabilities through a common graphics API.

Individual protocol implementations must not leak unnecessary protocol-specific details into applications consuming the library.

### 6.2 Keyboard protocols

Targets:

- Kitty Keyboard Protocol.
- Xterm modifyOtherKeys.
- Traditional VT keyboard handling.
- Extended keyboard reporting where supported.

### 6.3 Clipboard protocols

Targets:

- OSC 52.
- Kitty clipboard extensions.

Clipboard access should distinguish between reading and writing capabilities.

### 6.4 Other terminal protocols

Additional targets:

- OSC 8 hyperlinks.
- OSC 4 color queries and modifications.
- OSC 10/11 foreground and background colors.
- OSC 7 working-directory reporting.
- OSC 9/99 notifications.
- OSC 133 shell integration.
- DEC private modes.
- SGR mouse reporting.
- Focus events.
- Bracketed paste.
- Synchronized output.
- XTGETTCAP.
- DECRQSS.

Protocol implementations should be independently testable.

## 7. Terminal Capability Detection

Capability detection is a shared library feature.

Applications must not need to implement their own terminal detection.

The capability API should distinguish between:

- Supported: The terminal has advertised the capability.
- Verified: An active probe successfully demonstrated the capability.
- Unsupported: The capability was explicitly determined to be unavailable.
- Unknown: The capability has not been tested or cannot be determined.

Terminal names, environment variables, and terminfo entries may provide useful hints, but must not be treated as definitive proof of modern protocol support.

The capability API should provide structured results for:

- Graphics.
- Colors.
- Keyboard.
- Mouse.
- Clipboard.
- Hyperlinks.
- Terminal modes.
- Other extensions.

Detection must account for terminal multiplexers and remote sessions where possible.

Queries must have appropriate timeouts and must not leave the terminal in an altered state.

## 8. Unified Rendering API

Graphics utilities should consume a common rendering interface.

For example:

```text
                 icat
                   |
             Image Renderer
                   |
          Terminal Capabilities
                   |
        +----------+----------+
        |          |          |
      Kitty      Sixel      iTerm2
        |          |          |
        +----------+----------+
                   |
             ANSI fallback
```

The renderer should:

1. Receive an image and rendering options.
2. Determine available terminal capabilities.
3. Select the best supported protocol.
4. Render the image.
5. Handle cleanup and image deletion where applicable.
6. Provide meaningful errors when rendering is unavailable.

Applications should also be able to explicitly select a rendering backend.

The same principle should apply to keyboard input, clipboard functionality, and other protocol families.

## 9. Media Handling

Media handling should remain separate from terminal protocol implementations.

An image decoder should not need to know whether the terminal supports Kitty graphics or Sixel.

Likewise, a graphics protocol implementation should consume image data without being responsible for decoding every possible image format.

Initial image functionality:

- PNG.
- JPEG.
- GIF.
- BMP.
- WebP.
- SVG, where practical.

Initial video functionality:

- Common container formats.
- Common video codecs.
- Frame extraction.
- Metadata inspection.
- Thumbnail generation.

Initial document functionality:

- PDF.
- Plain text.
- Supported document formats as dependencies permit.

Avoid introducing large mandatory dependencies when optional integrations are sufficient.

Third-party dependencies should be evaluated for licensing, portability, maintenance, and offline build requirements. Vendor dependencies where appropriate and consistent with the existing project family.

## 10. Testing and Compatibility

Testing must cover both the individual protocol implementations and actual terminal behavior.

Primary test targets:

- Kitty.
- Ghostty.

Additional terminals should be added as compatibility testing expands.

### Unit tests

Test:

- Protocol encoders.
- Protocol response parsers.
- Capability handling.
- Image transformations.
- Input decoding.
- Error handling.

### Integration tests

Exercise complete protocol interactions using pseudo-terminals and controlled terminal responses.

### Compatibility tests

Test actual terminal emulators.

The test suite should distinguish between protocol detection and successful functionality.

For graphics, test individual features rather than simply checking whether a terminal supports the graphics protocol.

For example:

- Kitty image transmission.
- Image placement.
- Image deletion.
- Image cropping.
- Animation.
- Multiple simultaneous images.

### Diagnostic command

Provide a diagnostic interface:

```bash
util-terminal detect
util-terminal test
util-terminal test graphics
util-terminal test keyboard
util-terminal test clipboard
util-terminal test kitty-graphics
```

Individual tests should report:

- Test name.
- Protocol.
- Result.
- Failure reason.
- Terminal response, where appropriate.

Visual tests should also be available for functionality that cannot be reliably verified through a protocol response alone.

## 11. Documentation

Documentation should follow the existing project conventions.

`docs/protocols/` should document:

- Protocol specifications.
- Supported features.
- Implementation limitations.
- Compatibility information.
- Relevant upstream references.

`docs/decisions/` should contain architectural decision records explaining why important implementation choices were made.

Manpages should follow the existing project manpage template.

Public library APIs should be documented independently of their command-line interfaces.

## 12. Development Phases

### Phase 1: Foundation

- Establish project structure.
- Integrate util-core.
- Establish public library interfaces.
- Implement terminal capability detection.
- Implement protocol testing infrastructure.
- Establish Kitty and Ghostty as compatibility targets.

### Phase 2: Graphics

- Implement Kitty Graphics Protocol.
- Implement Sixel.
- Implement iTerm2 Inline Images.
- Establish unified graphics rendering API.
- Implement `icat`.

### Phase 3: Terminal interaction

- Kitty Keyboard Protocol.
- OSC 52 clipboard.
- OSC 8 hyperlinks.
- Mouse reporting.
- Focus events.
- Bracketed paste.
- Implement relevant utilities.

### Phase 4: Image utilities

- `igrep`.
- `iview`.
- `iinfo`.
- `iconvert`.
- `iresize`.
- `ithumb`.

### Phase 5: Video

- Video metadata.
- Frame extraction.
- Thumbnail generation.
- Video playback.
- Video browsing and searching.

### Phase 5b: Audio

- Audio metadata (pure Zig for common formats).
- Playback through a system audio sink.
- Search, cover art, waveform display.

### Phase 6: Documents and additional utilities

- PDF rendering.
- Document inspection.
- Document search.
- Themes and font utilities.
- Additional terminal extensions.

Phases are suggested development groupings, not mandatory release boundaries.

## 13. Non-Goals

The project is not intended to:

- Become a terminal emulator.
- Replace libghostty-vt.
- Depend on Kitty's executable or implementation.
- Require Ghostty to be installed.
- Create separate utilities for each graphics protocol.
- Duplicate functionality already provided by util-core.
- Require every terminal to support every protocol.
- Require every media utility to use terminal graphics.

## 14. Acceptance Criteria

The initial project is considered ready for its first functional release when:

1. It builds as a Zig library std.Io interface.
2. It consumes util-core through its intended public interface.
3. It supports the established multicall and individual executable build models.
4. It has working terminal capability detection.
5. It has an independently implemented Kitty Graphics Protocol client.
6. It has a unified graphics backend interface.
7. `icat` works in both Kitty and Ghostty.
8. Unsupported graphics protocols produce useful errors or fallbacks.
9. Protocol implementations have automated tests.
10. Documentation covers the public API and supported functionality.

---

## 15. Guiding Principle

**Implement functionality once, expose it through reusable libraries, and provide unified utilities that select the appropriate implementation at runtime.**

The project should favor protocol independence, modularity, portability, and compatibility over terminal-specific assumptions.



Optinal Terminal Emulators to test aginst beyond Ghostty and Kitty
==============================================================
WezTerm	https://github.com/wezterm/wezterm.git	Rust
Foot	https://codeberg.org/dnkl/foot.git	C
Konsole	https://invent.kde.org/utilities/konsole.git	C++
Contour	https://github.com/contour-terminal/contour.git	C++
Alacritty	https://github.com/alacritty/alacritty.git	Rust
XTerm	https://gitlab.freedesktop.org/xorg/app/xterm.git	C

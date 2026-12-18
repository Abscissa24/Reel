# Reel

A minimal video player for [Sleex](https://github.com/AxOS-project/sleex),
written in Rust and QML, built on Qt 6 and
[sleex-ui-kit](https://github.com/AxOS-project/sleex-ui-kit).

It is made for Sleex but runs on any Linux distribution with Qt 6 and Rust
installed, as long as the necessary dependencies are available.

## Features

- **Floating control bar** with a scrubbing seek bar, buffered-range shading,
  and a live frame preview with target time while hovering or dragging.
- **Hover previews** generated in the background for the whole video
  (coarse-to-fine), cached in `~/.cache/reel/previews`, with an exact frame
  extracted for the hovered second.
- **Volume slider** in the control bar, plus mouse wheel over the video.
- **Stats overlay** (`i`), mpv-style: codecs, resolution, frame rate,
  bitrates, container, track counts and active subtitle.
- **Subtitles**: embedded tracks and sidecar `.srt`/`.vtt`/`.ass`/`.ssa`
  files next to the video are auto-detected (sidecar preferred), converted
  to SRT with ffmpeg when needed, and rendered as an overlay.
- **Frame generation** via [lsfg-vk](https://lsfg-vk.dev).
- **Settings menu** (gear button, or `,`) for hover preview, subtitles, loop
  playback, stats, subtitle track selection and frame generation. Settings
  persist in `~/.config/reel/config.json`.

## Building

### Dependencies

- Rust & Cargo
- Qt 6 (`qt6-base`, `qt6-declarative`, `qt6-multimedia`,
  `qt6-multimedia-ffmpeg`, `qt6-svg`)
- `ffmpeg` (media info and subtitle conversion)
- `sleex-ui-kit`

### Compile & Run

```sh
cargo run --release -- /path/to/video.mp4
```

### Arch / AxOS Package

```sh
makepkg -si
```

## Keys

| Key | Action |
| --- | --- |
| `Space` / `k` | Play / pause |
| `←` / `→` | Seek 5 s |
| `j` / `l` | Seek 10 s |
| `↑` / `↓` | Volume |
| `n` / `p` | Next / previous video |
| `[` / `]` | Playback speed |
| `m` | Mute |
| `f` | Fullscreen |
| `i` | Stats overlay |
| `s` | Cycle subtitles |
| `g` | Frame generation |
| `,` | Settings |
| `Ctrl+O` | Open file |

## Frame Generation

Requires the [lsfg-vk](https://lsfg-vk.dev) Vulkan layer and your
`lsfg-vk.dll` from Lossless Scaling. Select the DLL in
Settings → Frame Generation, then toggle with `g` or the button in the
control bar. Toggling relaunches Reel on the Vulkan backend with the layer
enabled, preserving the current file, position and play state. The
multiplier is fixed at 2x.

## License

Licensed under the [GNU General Public License v3.0](LICENSE).
`qml/BarButton.qml` is adapted from [Voxel](https://github.com/AxOS-project/Voxel).

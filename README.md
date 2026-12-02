# GOP Analyzer – VLC extension

A VLC 3.0 extension that shows the **frame types (I / P / B)**, **frame sizes** and the **GOP structure** of the video that is open in VLC. It also exports every frame to a **CSV file**.

The extension reads the video file directly in Lua. You do **not** need ffprobe, FFmpeg or any other external tool.

![GOP Analyzer window in VLC](docs/screenshot.png)

## Features

- Frame-type statistics: count, share, and average, minimum and maximum size of I-, P- and B-frames.
- GOP analysis:
  - the most common GOP pattern (e.g. `IBBPBBPBBPBB`),
  - the distribution of **N** (GOP length) and the average GOP length,
  - the distribution of **M** (distance between reference frames).
- Average video bitrate and compression ratio compared with uncompressed 4:2:0 video.
- Video information: codec, profile and level, resolution, display aspect ratio (MPEG-2), frame rate, interlacing and field order, and container.
- **Automatic CSV export** of every frame, saved next to the video after each analysis.
- New videos are analysed automatically while the extension window is open, so each file gets its own CSV.

## Supported formats

The format is detected from the file content, not from the file extension. For example, an MPEG-TS recording saved as `.mpg` is handled correctly.

| Container | File extensions | Video codecs |
|---|---|---|
| MPEG Program Stream (DVD, VCD) | `.mpg`, `.mpeg`, `.vob` | MPEG-1, MPEG-2 |
| MPEG Transport Stream (DVB-C/T/S) | `.ts`, `.mpg` | MPEG-1, MPEG-2 |
| M2TS (192-byte packets) | `.m2ts`, `.mts` | MPEG-1, MPEG-2 |
| MPEG video elementary stream | `.m2v` | MPEG-1, MPEG-2 |
| MP4 / QuickTime | `.mp4`, `.m4v`, `.mov` | H.264 (`avc1`, `avc3`), HEVC (`hvc1`, `hev1`) |
| Matroska | `.mkv` | H.264, HEVC, MPEG-1, MPEG-2 |

The following are **not supported**: H.264 and HEVC inside MPEG-TS, VP8, VP9 and AV1 (WebM), fragmented MP4, AVI, and MKV tracks with zlib or LZO content compression. For these the extension shows a clear error message instead of wrong data. MKV header-stripping compression is supported.

## Requirements

- **VLC 3.0.x**.
- Nothing else.

## Installation

1. Download `gop_analyzer.lua`.
2. Copy it into the VLC extensions folder. Create the `lua/extensions` folders if they do not exist.

   | OS | Folder |
   |---|---|
   | Windows | `%APPDATA%\vlc\lua\extensions\` |
   | macOS | `~/Library/Application Support/org.videolan.vlc/lua/extensions/` |
   | Linux | `~/.local/share/vlc/lua/extensions/` |

3. Restart VLC.
4. Open a video and choose **View → GOP Analyzer**. On macOS the menu is **VLC → Extensions → GOP Analyzer**.

## Usage

1. Open a local video file in VLC.
2. Start the extension (**View → GOP Analyzer**). The analysis runs immediately.
3. The window shows the summary, and the CSV file is saved next to the video.
4. Open another video while the window is still open. It is analysed automatically.

Buttons:

- **Analyze** runs the analysis again for the current video.
- **Export CSV** saves the CSV to the path in the text field. If that path points to a file that was not created by this extension, you have to click twice to overwrite it.
- **Close** closes the extension.

## Output

### Summary window

| Item | Meaning |
|---|---|
| length | Number of frames and duration (frames ÷ frame rate). |
| average video bitrate | Sum of all frame sizes × 8 ÷ duration. Video only, without audio and container overhead. |
| compression ratio | Bitrate of uncompressed 4:2:0 video (width × height × 12 bits × fps) ÷ average video bitrate. |
| type table | Count, share, and average, minimum and maximum size per frame type. |
| GOPs | Number of complete GOPs. A GOP runs from an I-frame up to the next I-frame, without including it. Frames before the first I-frame and the last, possibly incomplete GOP are not counted. |
| most common GOP | The most frequent frame-type pattern of a complete GOP, in display order. |
| N | GOP length (frames per GOP) with its distribution. |
| M | Distance between consecutive reference frames (I or P) with its distribution. For example, `IBBP` gives M = 3. |
| Skipped | Frames at the start of a recording that cannot be decoded. They are left out exactly like FFmpeg and ffprobe do (see below). |

### CSV file

- **File name:** `<video name>_<extension>_frames.csv`. For example, `movie.ts` gives `movie_ts_frames.csv`. Keeping the extension in the name means that `movie.ts` and `movie.mp4` do not overwrite each other's CSV.
- **Location:** the CSV is saved next to the video. If that folder is read-only, it is saved in the home folder. A file with the same name that was not created by this extension is never overwritten. In that case a numbered name such as `movie_ts_frames_2.csv` is used.
- **Format:** comma-separated values with a dot as the decimal separator, UTF-8, CRLF line endings and one header row.

| Column | Description |
|---|---|
| `frame` | Frame number in display order, starting at 1. |
| `time_s` | Presentation time in seconds, relative to the first frame. |
| `type` | `I`, `P` or `B`. `?` means the type could not be determined. |
| `size_bytes` | Coded size of the frame in bytes. |
| `size_kB` | The same size in kB (1 kB = 1000 bytes). |
| `gop` | Index of the GOP the frame belongs to. `0` means a frame before the first I-frame. |
| `gop_position` | Position of the frame within its GOP, where 1 is the I-frame. |
| `interlaced` | `1` for an interlaced frame and `0` for a progressive one. Empty if unknown. |
| `tff` | `1` if the top field comes first. Empty if unknown. |

Example:

```csv
frame,time_s,type,size_bytes,size_kB,gop,gop_position,interlaced,tff
1,0.000,I,26146,26.146,1,1,1,1
2,0.040,B,25853,25.853,1,2,1,1
3,0.080,B,22035,22.035,1,3,1,1
4,0.120,P,42451,42.451,1,4,1,1
```

The values match what `ffprobe` reports for the same video:

```sh
ffprobe -v error -select_streams v:0 \
  -show_entries frame=pict_type,pkt_size,interlaced_frame,top_field_first \
  -of csv=p=0 input_file
```

- **Frame size** is the size of the coded frame in the video elementary stream, without TS/PES/pack headers or MP4/MKV container data. This is the same value as ffprobe's `pkt_size`.
- **Frame order** is display order, which is the order of `ffprobe -show_frames`. It is not decoding order.

## How it works

Everything is plain Lua 5.1, the Lua version built into VLC 3.

1. **Format detection.** The extension recognises the file type from its first bytes: MP4/MOV box types, the EBML magic number for MKV, repeating `0x47` sync bytes every 188 or 192 bytes for TS/M2TS, a pack header for MPEG-PS, and a sequence header for an elementary stream.
2. **Demultiplexing.**
   - **MPEG-PS:** reads pack headers and PES packets (both MPEG-1 and MPEG-2 PES syntax) and uses the first video stream.
   - **MPEG-TS / M2TS:** reads PAT and PMT to find the first video PID. Video PES data that arrives before the PMT is buffered. The extension resyncs after damaged data, ignores packets with the transport-error flag, and detects scrambled streams.
   - **MP4/MOV:** reads the `moov` sample tables (`stsz`, `stco`/`co64`, `stsc`, `stts`, `ctts`, `elst`). For each sample it reads only the NAL unit headers it needs.
   - **MKV:** an EBML reader handles unknown-size elements, as in live recordings, and header-stripping compression.
3. **Frame type.**
   - **MPEG-1/2:** `picture_coding_type` from the picture header, plus the picture coding extension for interlacing, field order and field pictures.
   - **H.264 and HEVC:** `slice_type` from the slice header of the first slice of each frame, decoded with Exp-Golomb codes. For HEVC this uses `num_extra_slice_header_bits` from the PPS in `hvcC`.
4. **Frame size.**
   - **MPEG-1/2:** the distance between picture boundaries in the elementary stream. A sequence header or GOP header belongs to the picture that follows it.
   - **MP4 and MKV:** the sample or block size.
5. **Display order.**
   - **MPEG-1/2:** the standard decoder reordering rule. An I- or P-frame is output when the next I- or P-frame arrives, and B-frames are output immediately.
   - **MP4:** sorted by composition time (DTS + `ctts`).
   - **MKV:** sorted by block timestamp.
6. **Matching FFmpeg.** When a recording starts mid-stream, FFmpeg cannot decode some of the first frames:
   - B-frames of an open GOP before two reference frames are available,
   - P-frames before the first I-frame or sequence/GOP header,
   - in MP4, frames before the start of the edit list.

   The extension applies the same rules, so its frame count matches ffprobe.

## License

Released under the [MIT License](LICENSE).

# FFmpegDTS — third-party notice

`FFmpegDTS.xcframework` lets Hi-Res Player play the DTS surround stream inside "DTS CD" WAV files.

It contains:

- **FFmpeg 9.1** (https://ffmpeg.org), `libavcodec` + `libavutil` only, built with
  `scripts/build-ffmpeg-dts.sh` from the signed release tarball
  (SHA-256 `1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433`).
  Configure: `--disable-everything --enable-decoder=dca --enable-parser=dca --disable-avformat
  --disable-avfilter --disable-swscale --disable-swresample --disable-avdevice --disable-network
  --disable-autodetect --enable-small --enable-static --disable-shared --enable-pic` (no `--enable-gpl`,
  no `--enable-nonfree`), so FFmpeg's configure reports the licence as **LGPL version 2.1 or later**.
- **shim/hr_dts.c, hr_dts.h** — a small C wrapper written for this app, also offered under LGPL-2.1-or-later.

FFmpeg is free software; you can redistribute it and/or modify it under the terms of the GNU Lesser General
Public License as published by the Free Software Foundation; either version 2.1 of the License, or (at your
option) any later version. Full licence text: https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html

The library ships as a separate dynamic framework (`Frameworks/FFmpegDTS.framework` inside the app), so it can
be replaced: rebuild it from the FFmpeg source with the script above and drop in the new xcframework.
The FFmpeg source code is at https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz.

"DTS" is a trademark of its owner; this project is not affiliated with or endorsed by them.

# Kindle dictionary audio decoder

The standalone `ffmpeg` executable comes from the unmodified [FFmpeg 7.1.6 sources](https://ffmpeg.org/releases/ffmpeg-7.1.6.tar.xz). It includes only local audio decoding and PCM output and is licensed under the LGPL version 2.1 or later. See [COPYING.LGPLv2.1](COPYING.LGPLv2.1).

The corresponding source archive is `ffmpeg-7.1.6.tar.xz`. It accompanies the plugin release and is also available from FFmpeg at the link above. Build or replace the standalone decoder with `kindle/build-audio.sh` from the plugin repository and Zig 0.15.2. The executable includes the musl and Zig runtime components described in [RUNTIME-LICENSES.txt](RUNTIME-LICENSES.txt).

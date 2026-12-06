#!/bin/sh
# Build the standalone Kindle decoder from the unmodified FFmpeg source release.
# Run with Zig 0.15.2 on PATH. Pass the source tarball, or download the pinned release.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
version=7.1.6
sha256=d1406dea139dba8b99409d78222272fe25fe30cc5dad7e11c70874f45e4ed17f
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
archive="ffmpeg-$version.tar.xz"

if [ $# -gt 0 ]; then
    cp "$1" "$tmp/$archive"
else
    curl -fLsS "https://ffmpeg.org/releases/$archive" -o "$tmp/$archive"
fi
cd "$tmp"
printf '%s  %s\n' "$sha256" "$archive" | shasum -a 256 -c
tar -xf "$archive"

if [ "${MDICT_FFMPEG_SOURCE_ONLY:-0}" != 1 ]; then
    mkdir obj
    cd obj
    "../ffmpeg-$version/configure" \
        --enable-cross-compile --arch=arm --target-os=linux --cc="zig cc -target arm-linux-musleabi" \
        --ar="zig ar" --ranlib="zig ranlib" --disable-asm --disable-stripping \
        --extra-ldflags="-static -s" --enable-small --disable-autodetect --disable-everything --disable-doc \
        --disable-network --disable-avdevice --disable-swscale --disable-postproc --disable-ffprobe --disable-ffplay \
        --enable-ffmpeg --enable-protocol=file --enable-muxer=pcm_s16le \
        --enable-demuxer=aac,mp3,mov,wav,ogg,flac --enable-parser=aac,mpegaudio,flac,vorbis,opus \
        --enable-decoder=aac,mp3,flac,vorbis,opus,pcm_s16le,pcm_s24le,pcm_u8,pcm_s32le,pcm_f32le,pcm_alaw,pcm_mulaw \
        --enable-encoder=pcm_s16le --enable-filter=aresample
    make -j "${JOBS:-4}" ffmpeg
    install -m 0755 ffmpeg "$root/mdict.koplugin/kindle/ffmpeg"
    cd ..
fi

# Release the corresponding source alongside the install ZIP.
mkdir -p "$root/dist"
cp "$archive" "$root/dist/$archive"

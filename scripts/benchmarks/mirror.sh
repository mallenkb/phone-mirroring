#!/usr/bin/env bash
# Optimized, headless comparison. Requires Swift, Git and FFmpeg with libx264/libx265.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
src=Sources/PhoneRelay/Mirror
git show "v1.0.52:$src/MirrorVideoDecoder.swift" > "$work/baseline.swift"
cp "$src/MirrorVideoDecoder.swift" "$work/current.swift"
sed '/^enum MirrorVideoCodec:/,/^}/!d' "$src/MirrorVideoFormat.swift" > "$work/codec.swift"
cp scripts/benchmarks/video.swift "$work/main.swift"
cd "$work"
for codec in 264 265; do
    format=h264
    if [[ "$codec" == 265 ]]; then format=hevc; fi
    ffmpeg -v error -f lavfi -i testsrc2=size=1920x1080:rate=60 -frames:v 120 \
        -threads 3 -c:v "libx$codec" -preset ultrafast -b:v 12M -g 180 -bf 0 \
        "-x$codec-params" "aud=1:repeat-headers=1:pools=2:log-level=error" -f "$format" "h$codec"
done
for version in baseline current; do
    swiftc -O codec.swift "$version.swift" main.swift -o "$version"
    "./$version" "$version"
done
for codec in h264 h265; do
    cmp "baseline-$codec.bin" "current-$codec.bin"
    echo "$codec sample data matches"
done

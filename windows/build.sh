#!/bin/bash
# Builds Batron for Windows (64-bit Intel/AMD and ARM) from any OS with Go installed.
#   VERSION=1.4.0 ./build.sh      → dist/Batron-windows-x64.exe, dist/Batron-windows-arm64.exe
set -euo pipefail
cd "$(dirname "$0")"
VERSION="${VERSION:-0.0.0}"

# Icon, version details and the manifest (per-monitor DPI, no admin rights) for the .exe.
go run github.com/tc-hib/go-winres@v0.3.3 make --in winres/winres.json --arch amd64,arm64 \
    --product-version "$VERSION" --file-version "$VERSION"

mkdir -p dist
for arch in amd64 arm64; do
    name="x64"; [ "$arch" = "arm64" ] && name="arm64"
    # -trimpath: no paths from the build machine end up inside the program.
    GOOS=windows GOARCH=$arch go build -trimpath \
        -ldflags "-H windowsgui -s -w -X main.version=$VERSION" \
        -o "dist/Batron-windows-$name.exe" .
    echo "Built dist/Batron-windows-$name.exe"
done

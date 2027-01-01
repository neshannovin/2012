#!/usr/bin/env bash
set -euo pipefail
platform="${1:?platform}"
root="$PWD"
out="$root/.native-dist/$platform"
src="$(mktemp -d)"
trap 'rm -rf "$src"' EXIT
version=v1.19.27
git clone --depth 1 --branch "$version" https://github.com/MetaCubeX/mihomo.git "$src"
mkdir -p "$out/LICENSES"
cd "$src"
cp LICENSE "$out/LICENSES/Mihomo-LICENSE.txt"
git rev-parse HEAD > "$out/LICENSES/Mihomo-revision.txt"
go mod vendor
tar --exclude=.git -czf "$root/.native-dist/Mihomo-$version-$platform-source.tar.gz" .
case "$platform" in
android)
  export GOOS=android GOARCH=arm64 CGO_ENABLED=1
  export CC="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android29-clang"
  export CGO_LDFLAGS="-Wl,-z,max-page-size=16384"
  target="$root/app/android/app/src/main/jniLibs/arm64-v8a/libmihomo.so"
  mkdir -p "$(dirname "$target")"
  args=(-buildmode=pie)
  ;;
windows)
  export GOOS=windows GOARCH=amd64 CGO_ENABLED=0
  target="$out/mihomo.exe"
  args=()
  ;;
*) exit 2;;
esac
go build -mod=vendor -trimpath -tags with_gvisor -ldflags "-s -w -X github.com/metacubex/mihomo/constant.Version=$version" "${args[@]}" -o "$target" .

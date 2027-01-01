#!/usr/bin/env bash
# Build the upstream Android PIE against Bionic with the same NDK as the VPN host.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
build="$root/.native-src/aether/psiphon-build.sh"
[[ -f "$build" ]] || { echo "Fetch Aether first"; exit 1; }
staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT
status=0
for abi in ${SOHRABI_ABIS:-arm64-v8a}; do
  case "$abi" in
    armeabi-v7a) arch=arm; arm=7 ;;
    arm64-v8a) arch=arm64; arm= ;;
    x86_64) arch=amd64; arm= ;;
  esac
  out="$root/app/android/app/src/main/jniLibs/$abi"
  licenses="$root/.native-dist/android/LICENSES/$abi"
  case "$abi" in
    arm64-v8a) target=aarch64-linux-android ;;
    armeabi-v7a) target=armv7a-linux-androideabi ;;
    x86_64) target=x86_64-linux-android ;;
  esac
  export CC="$NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin/${target}29-clang"
  export CGO_LDFLAGS="-Wl,-z,max-page-size=16384 -Wl,-z,common-page-size=16384"
  test -x "$CC"
  if bash "$build" android "$arch" "$staging/$abi" "$arm" "$licenses"; then
    mkdir -p "$out"
    install -m 755 "$staging/$abi/psiphon-tunnel-core" "$out/libpsiphon-tunnel-core.so"
  else
    echo "::warning::Optional Psiphon unavailable for $abi"
    status=1
  fi
  # Three Go architectures otherwise retain three sets of compiled packages.
  go clean -cache
  df -h
done
bash "$root/scripts/native/stage-notices.sh" "$root/.native-dist/android/LICENSES"
exit "$status"

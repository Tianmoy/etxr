#!/usr/bin/env bash
# Reproducible Linux amd64 releases for the cross-core integration test.
set -Eeuo pipefail
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
curl -fsSL --retry 3 -o "$tmp/xray.zip" \
  https://github.com/XTLS/Xray-core/releases/download/v26.12.22/Xray-linux-64.zip
curl -fsSL --retry 3 -o "$tmp/mihomo.gz" \
  https://github.com/MetaCubeX/mihomo/releases/download/v1.19.36/mihomo-linux-amd64-v1.19.36.gz
curl -fsSL --retry 3 -o "$tmp/sing-box.tar.gz" \
  https://github.com/SagerNet/sing-box/releases/download/v1.14.12/sing-box-1.14.12-linux-amd64.tar.gz
(
  cd "$tmp"
  sha256sum -c <<'CHECKSUMS'
70d9c5eaee8950b117c1a00ee118ae1e65d3bfd4217c7447a4b37b0cb9d7d34e  xray.zip
05b3d60ccfd828ce62f5b70e1e24f15b8e4cda312e4795d82775ed3ce0c0ffcf  mihomo.gz
46c37c49897680f296d2af2b142ddc02fce6f9db139ffbf51b61389f6c22be2a  sing-box.tar.gz
CHECKSUMS
  unzip -q xray.zip xray
  gzip -d mihomo.gz
  tar -xzf sing-box.tar.gz --strip-components=1 sing-box-1.14.12-linux-amd64/sing-box
  chmod 700 xray mihomo sing-box
)
XRAY="$tmp/xray" MIHOMO="$tmp/mihomo" SING_BOX="$tmp/sing-box" python3 tests/mihomo-test.py

#!/bin/sh
# Build rnnoise.dll (Xiph RNNoise, BSD-3-Clause) for win-arm64 with MSYS2's clangarm64 toolchain.
# NuGet's RNNoise packages ship win-x64/x86 and Linux binaries only. The model (rnnoise_data.c)
# is downloaded and checked against the hash the RNNoise repo pins in model_version.
#   native/build-rnnoise.sh [rnnoise-checkout-dir]   -> native/win-arm64/rnnoise.dll
set -e
here=$(cd "$(dirname "$0")" && pwd)
src=${1:-$here/rnnoise-src}
[ -d "$src" ] || git clone https://github.com/xiph/rnnoise.git "$src"
cd "$src"
hash=$(cat model_version)
model=rnnoise_data-$hash.tar.gz
[ -f "$model" ] || curl -sL -o "$model" "https://media.xiph.org/rnnoise/models/$model"
echo "$hash  $model" | sha256sum -c -
tar xzf "$model"
mkdir -p "$here/win-arm64"
/c/msys64/clangarm64/bin/clang -O2 -shared -o "$here/win-arm64/rnnoise.dll" \
  -DRNNOISE_BUILD -DDLL_EXPORT -DWIN32 -Iinclude -Isrc \
  src/denoise.c src/rnn.c src/pitch.c src/kiss_fft.c src/celt_lpc.c src/nnet.c src/nnet_default.c \
  src/parse_lpcnet_weights.c src/rnnoise_data.c src/rnnoise_tables.c
echo "built $here/win-arm64/rnnoise.dll (rnnoise $(git rev-parse --short HEAD), model ${hash%${hash#????????}})"

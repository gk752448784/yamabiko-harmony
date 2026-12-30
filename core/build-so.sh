#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
OUT_DIR="${SCRIPT_DIR}/out/arm64-v8a"
APP_LIBS="${ROOT_DIR}/app/entry/libs/arm64-v8a"
APP_INC="${ROOT_DIR}/app/entry/src/main/cpp/include"

chmod +x "${SCRIPT_DIR}/ohos-cc.sh"
export PATH="${HOME}/.local/share/go/bin:${PATH}"
export GOPROXY="${GOPROXY:-https://goproxy.cn,direct}"
export CGO_ENABLED=1
# GOOS=android avoids initial-exec TLS (R_AARCH64_TLS_TPREL64) which HarmonyOS musl dlopen rejects.
export GOOS=android
export GOARCH=arm64
export CC="${SCRIPT_DIR}/ohos-cc.sh"
export CGO_CFLAGS="-fPIC"
export CGO_LDFLAGS="-fuse-ld=lld -Wl,-soname,libtsubasa_core.so"

mkdir -p "${OUT_DIR}" "${APP_LIBS}" "${APP_INC}"
cd "${SCRIPT_DIR}/tsubasa"
go build -tags netgo -buildvcs=false -trimpath -ldflags="-s -w" -buildmode=c-shared \
  -o "${OUT_DIR}/libtsubasa_core.so" ./cmd/ohosbridge

cp -f "${OUT_DIR}/libtsubasa_core.so" "${APP_LIBS}/libtsubasa_core.so"
cp -f "${OUT_DIR}/libtsubasa_core.h" "${APP_INC}/libtsubasa_core.h"
echo "OK: built ${APP_LIBS}/libtsubasa_core.so"
ls -lh "${APP_LIBS}/libtsubasa_core.so"

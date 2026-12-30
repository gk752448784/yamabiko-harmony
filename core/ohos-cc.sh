#!/usr/bin/env bash
set -euo pipefail

NDK="${HARMONYOS_NDK:-/home/cloud/.local/share/harmonyos/command-line-tools/sdk/default/openharmony/native}"
CLANG="${NDK}/llvm/bin/clang"
SYSROOT="${NDK}/sysroot"

args=()
for arg in "$@"; do
  if [[ "$arg" == "-llog" ]]; then
    continue
  fi
  args+=("$arg")
done

exec "${CLANG}" --target=aarch64-linux-ohos --sysroot="${SYSROOT}" "${args[@]}"

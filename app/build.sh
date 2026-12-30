#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOOLS_DIR="/home/cloud/.local/share/harmonyos/command-line-tools"
HVIGORW="${TOOLS_DIR}/bin/hvigorw"
OHPM="${TOOLS_DIR}/bin/ohpm"
STAGE_DIR="/tmp/yamabiko-harmony-build"
DIST_DIR="${SCRIPT_DIR}/dist"
OUT_HAP="${DIST_DIR}/yamabiko-harmony-unsigned.hap"

export DEVECO_SDK_HOME="${TOOLS_DIR}/sdk"
export PATH="${TOOLS_DIR}/tool/node/bin:${TOOLS_DIR}/bin:${PATH}"

if [[ ! -f "${SCRIPT_DIR}/entry/libs/arm64-v8a/libtsubasa_core.so" ]]; then
  echo "libtsubasa_core.so missing, building Go core first..."
  bash "${SCRIPT_DIR}/../core/build-so.sh"
fi

rm -rf "${STAGE_DIR}"
mkdir -p "${STAGE_DIR}" "${DIST_DIR}"
rsync -a --exclude 'dist' --exclude '.hvigor' --exclude 'oh_modules' --exclude 'entry/oh_modules' --exclude 'entry/build' --exclude 'build' "${SCRIPT_DIR}/" "${STAGE_DIR}/"

cd "${STAGE_DIR}"
"${OHPM}" install --all
"${HVIGORW}" assembleHap --mode module -p product=default -p buildMode=debug --no-daemon

HAP_SRC="${STAGE_DIR}/entry/build/default/outputs/default/entry-default-unsigned.hap"
if [[ ! -f "${HAP_SRC}" ]]; then
  echo "ERROR: expected HAP not found at ${HAP_SRC}" >&2
  exit 1
fi

cp -f "${HAP_SRC}" "${OUT_HAP}"
echo "OK: built ${OUT_HAP}"
ls -lh "${OUT_HAP}"

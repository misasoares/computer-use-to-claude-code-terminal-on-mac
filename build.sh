#!/bin/bash
# Compila, monta o .app e assina com o certificado Apple Development
# (assinatura estável = o macOS não esquece as permissões a cada build).
# Uso: ./build.sh            -> gera build/MacComputerUse.app
#      ./build.sh --install  -> também instala em ~/Applications e abre
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/build/MacComputerUse.app"

swift build -c release --package-path "$ROOT"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/.build/release/MacComputerUse" "$APP/Contents/MacOS/"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/"

IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | grep -m1 'Apple Development' | awk '{print $2}')}"
if [[ -z "$IDENTITY" ]]; then
  echo "Nenhum certificado Apple Development encontrado; assinando ad-hoc (as permissões vão resetar a cada build)." >&2
  IDENTITY="-"
fi
codesign --force --timestamp=none --options runtime --sign "$IDENTITY" "$APP"
codesign --verify --strict "$APP"
echo "OK: $APP"

if [[ "${1:-}" == "--install" ]]; then
  pkill -x MacComputerUse 2>/dev/null || true
  sleep 0.5
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/MacComputerUse.app"
  cp -R "$APP" "$HOME/Applications/"
  open "$HOME/Applications/MacComputerUse.app"
  echo "Instalado e aberto: $HOME/Applications/MacComputerUse.app"
fi

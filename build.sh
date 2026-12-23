#!/bin/bash
# Compila, monta o .app e assina com o certificado Apple Development
# (assinatura estável = o macOS não esquece as permissões a cada build).
# Uso: ./build.sh            -> gera build/MacComputerUse.app
#      ./build.sh --install  -> também instala em ~/Applications e abre
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/build/MacComputerUse.app"

# Antes de compilar: sem o certificado, instalar por cima apagaria as permissões já dadas.
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')}"
if [[ -z "$IDENTITY" && "${1:-}" == "--install" ]]; then
  echo "ERRO: nenhum certificado Apple Development válido; não instalei para não perder as permissões." >&2
  if security find-identity -p codesigning | grep -q 'Apple Development.*EXPIRED'; then
    echo "O seu está VENCIDO. Renove em Xcode > Settings > Accounts > Manage Certificates > + > Apple Development." >&2
  fi
  echo "Para instalar assim mesmo (ad-hoc, permissões resetam a cada build): SIGN_IDENTITY=- ./build.sh --install" >&2
  exit 1
fi

swift build -c release --package-path "$ROOT"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/.build/release/MacComputerUse" "$APP/Contents/MacOS/"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/"

if [[ -z "$IDENTITY" ]]; then
  echo "Nenhum certificado Apple Development encontrado; assinando ad-hoc (as permissões vão resetar a cada build)." >&2
  IDENTITY="-"
fi
# As permissões do macOS ficam presas a este requisito. Usar a equipe (OU), e não o nome do certificado,
# faz com que elas sobrevivam à renovação anual.
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$ROOT/Resources/Info.plist")"
SIGN_ARGS=()
if [[ "$IDENTITY" != "-" ]]; then
  TEAM="$(security find-certificate -a -Z -p | awk -v id="$IDENTITY" '/^SHA-1 hash:/ {hit = ($3 == id)} hit && !/^SHA-/ {print}' \
    | openssl x509 -noout -subject -nameopt multiline 2>/dev/null | awk -F' = ' '/organizationalUnitName/ {print $2; exit}')"
  if [[ -n "$TEAM" ]]; then
    SIGN_ARGS=(-r="designated => identifier \"$BUNDLE_ID\" and anchor apple generic and certificate leaf[subject.OU] = \"$TEAM\"")
  fi
fi
codesign --force --timestamp=none --options runtime ${SIGN_ARGS[@]+"${SIGN_ARGS[@]}"} --sign "$IDENTITY" "$APP"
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

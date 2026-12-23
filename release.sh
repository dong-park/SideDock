#!/bin/bash
# package.json 의 버전으로 빌드해 GitHub Releases 에 올린다.
set -euo pipefail
cd "$(dirname "$0")"
VERSION=$(plutil -extract version raw package.json)
[ -f "$HOME/.config/sidedock/signing.keychain-db" ] || { echo "릴리스용 인증서가 없어요: ~/.config/sidedock"; exit 1; }
[ -z "$(git status --porcelain)" ] || { echo "커밋하지 않은 변경이 있어요."; exit 1; }
[ "$(git rev-parse HEAD)" = "$(git rev-parse '@{u}')" ] || { echo "먼저 push 해 주세요."; exit 1; }
rm -rf dist
APP="$PWD/dist/SideDock.app" ./build.sh
ditto -c -k --keepParent dist/SideDock.app dist/SideDock.zip
gh release create "v$VERSION" dist/SideDock.zip --target "$(git rev-parse HEAD)" --title "SideDock $VERSION" --generate-notes

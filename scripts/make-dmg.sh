#!/bin/zsh
# Builds dist/ClaudeLearn.dmg for sharing.
set -e
cd "${0:A:h}/.."
./scripts/build.sh
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
cp -R dist/ClaudeLearn.app "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname ClaudeLearn -srcfolder "$STAGE" -ov -format UDZO dist/ClaudeLearn.dmg
echo "Built $PWD/dist/ClaudeLearn.dmg"

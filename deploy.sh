#!/usr/bin/env bash
# Sync the dev copy of CafeRaidLoot into the Anniversary AddOns folder.
# Run after editing, then /reload in-game. (We copy rather than symlink because
# WoW, a Windows app, can't follow a WSL symlink, and creating a Windows-side
# symlink into Program Files needs admin.)
set -euo pipefail
SRC="$(cd "$(dirname "$0")" && pwd)"
DST="/mnt/c/Program Files (x86)/World of Warcraft/_anniversary_/Interface/AddOns/CafeRaidLoot"
rm -rf "$DST"
cp -r "$SRC" "$DST"
echo "Deployed CafeRaidLoot -> $DST"

#!/bin/bash
# usage: ./create-win-appimg.sh pkgdir win-appimg.exe
set -e

geturl(){ curl -fL --retry 3 --connect-timeout 5 "$@";}
INPUT="$(realpath "$1")"
OUTPUT="$(realpath "$2")"
cd "$INPUT"

sed -i 's/if \[ "$MAYBE_FIRST_START" = "true" \]; then/if true; then/;/MAYBE_FIRST_START/d' etc/profile
cmd //c msys2_shell.cmd -defterm -here -no-start -ucrt64 -c "pacman -Scc --noconfirm && rm -rf /etc/post-install /home"
sed -i '/if true; then/,/^fi$/d;/if \[ ! -d "${HOME}" \]; then/,/^fi$/c\
if [ ! -d "${HOME}" ]; then\
  HOME="$(cygpath -u "$USERPROFILE")"\
fi' etc/profile

cd "$(dirname "$0")"
# 神秘 Windows 执行 runner.exe 会弹出 Gameing Overlay
cp -f runner/target/release/runner.exe "$INPUT/run.exe"
URL="https://github.com/TRSSo/win-appimg/releases/download"
CHECKSUM="f9ea0769ebf372873ffdf438d403cfb4ecf49617c1d57aa605dfc784a8cd11ef"
NAME="win-appimg-cli-windows-x64.exe"
mkdir -p _cache
BASE="_cache/$NAME"
if [ ! -f "$BASE" ]; then
  geturl "$URL/v0.0.4/$NAME" -o "$BASE"
fi
echo "$CHECKSUM $BASE" | sha256sum --quiet --check
"$BASE" "$INPUT" "$OUTPUT" -- run.exe

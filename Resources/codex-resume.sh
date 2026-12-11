#!/bin/sh
# Runs as a child of the user's existing login shell, inheriting its PATH.
if [ "$#" -ne 2 ]; then
  printf '%s\n' 'Codex를 이어갈 수 없어요. 작업 폴더를 확인해 주세요.'
  exit 64
fi
directory=$1
mode=$2
case "$mode" in
  latest|choose) ;;
  *) exit 64 ;;
esac
if [ ! -d "$directory" ] || ! cd -- "$directory"; then
  printf '%s\n' '작업 폴더를 열 수 없어요. 폴더가 있는지 확인해 주세요.'
  exit 1
fi
if ! command -v codex >/dev/null 2>&1; then
  printf '%s\n' 'Codex를 찾지 못했어요. 이 터미널에서 Codex 설치 경로를 확인해 주세요.'
  exit 127
fi
if [ "$mode" = latest ]; then
  exec codex resume --last --cd "$directory"
else
  exec codex resume --cd "$directory"
fi

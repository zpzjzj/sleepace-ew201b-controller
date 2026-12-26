#!/bin/zsh
DIR="$(cd "$(dirname "$0")" && pwd)"
PORT=8766
if ! lsof -iTCP:$PORT -sTCP:LISTEN >/dev/null 2>&1; then
  nohup python3 "$DIR/server.py" >/tmp/sleepace-web.log 2>&1 &
  sleep 1
fi
open "http://localhost:$PORT"

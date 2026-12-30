#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(mktemp)
trap 'rm -f "$out"' EXIT
g++ -std=c++20 -Wall -Wextra -Werror -IUnreal/ActorSync/Source/ActorSync/Public test/space.cpp -o "$out"
python3 - <<'PY' | "$out"
import json
data = json.load(open("fixtures/v1.json"))
f = data["moving_origin"]
print(f["world_m"], f["origin_m"], f["local_cm"], f["world_mps"], f["origin_mps"],
      f["local_cmps"], data["partition"]["expires"], data["partition"]["return"])
PY
echo "C++ space, heartbeat, lease and snapshot cursor checks passed"

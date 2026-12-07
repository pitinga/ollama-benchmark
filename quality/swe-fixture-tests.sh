#!/bin/bash
set -euo pipefail
python3 -I - "$1" "$2" <<'PY'
import json,sys
from pathlib import Path
root=Path(sys.argv[1])
# Synthetic test adapter executes the candidate Python source only in the sandbox.
namespace={}
exec(compile((root/"answer.py").read_text(),"answer.py","exec"),namespace)
value=namespace.get("returned")
Path(sys.argv[2]).write_text(json.dumps({"tests":{"fix":"PASS" if value==2 else "FAIL","regression":"PASS" if isinstance(value,int) else "FAIL"}}))
PY

"""Run as the task's Python process so stopping the task also stops inference."""
import os
from pathlib import Path
import site
import sys

root = Path(__file__).resolve().parent
sys.path.insert(0, str(root))
site.addsitedir(str(root / ".venv" / "Lib" / "site-packages"))
os.environ["HF_HOME"] = str(root / "hf")
os.environ["HF_HUB_OFFLINE"] = "1"
os.environ["TRANSFORMERS_OFFLINE"] = "1"
sys.stdout = sys.stderr = open(root / "service-runtime.log", "a", encoding="utf-8", buffering=1)
sys.argv = [str(root / "server.py"), "--host", "100.77.59.20", "--port", "19086", "--device", "cuda"]

import server

server.main()

from pathlib import Path

# Source checkouts keep data and mod beside tools
_tools = Path(__file__).resolve().parent.parent
if _tools.name == "tools" and (_tools.parent / "data/missions.py").is_file():
    __path__.append(str(_tools.parent))

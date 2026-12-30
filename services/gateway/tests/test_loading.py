import importlib.util
from pathlib import Path


def test_hooks_load_the_way_litellm_loads_callbacks():
    """LiteLLM imports the callback file by path, without registering it in sys.modules."""
    path = Path(__file__).resolve().parents[1] / "atum_gateway" / "hooks.py"
    spec = importlib.util.spec_from_file_location("hooks_by_path", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    assert module.proton_meter is not None

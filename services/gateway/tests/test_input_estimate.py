"""Offline characterization of the intentional reservation safety margin."""
import copy
import json

import litellm

from atum_gateway.hooks import input_tokens


def test_dense_text_preserves_the_native_token_floor(monkeypatch):
    data = {"messages": [{"role": "user", "content": "1+" * 1000}]}
    monkeypatch.setattr(litellm, "token_counter", lambda *, messages: 2000)
    assert input_tokens(data) == 2000


def hermes_request():
    tools = [{"type": "function", "function": {
        "name": name, "description": "Read project evidence and return structured results. " * 12,
        "parameters": {"type": "object", "properties": {
            "path": {"type": "string", "description": "Absolute workspace file path"},
            "query": {"type": "string", "description": "Search expression"}},
            "required": ["path"]}}} for name in ("terminal", "read_file", "search", "write_file")]
    messages = [{"role": "system", "content": "Use tools to verify evidence. Preserve user data. " * 600}]
    for turn in range(60):
        messages.extend([
            {"role": "user", "content": f"Inspect project task {turn} and explain the results."},
            {"role": "assistant", "content": None, "tool_calls": [{"id": f"call_{turn}",
                "type": "function", "function": {"name": "read_file", "arguments":
                    json.dumps({"path": f"/workspace/task-{turn}.md"})}}]},
            {"role": "tool", "tool_call_id": f"call_{turn}", "content":
                "The implementation reads configuration, validates the request, and records the result. " * 100},
            {"role": "assistant", "content": "The evidence is consistent with the requested behavior."}])
    return {"model": "default", "messages": messages, "tools": tools, "max_tokens": 65536}


def test_hermes_text_estimate_has_an_intentional_serialized_size_margin():
    data = hermes_request()
    before = copy.deepcopy(data)
    estimate = input_tokens(data)
    # Native counter is available, including structured tool schemas. Current
    # gateway deliberately uses a more conservative transport-size floor instead.
    native = litellm.token_counter(model="gpt-4o", messages=data["messages"], tools=data["tools"])
    extras = {"tools": data["tools"]}
    size_floor = len(json.dumps([data["messages"], extras], ensure_ascii=False, default=str).encode()) // 3 + 1
    assert estimate >= native and estimate >= size_floor
    assert input_tokens({**data, "tools": []}) < estimate
    assert data == before
    print(f"HERMES_ESTIMATE native_with_tools={native} gateway={estimate} "
          f"margin_percent={(estimate / native - 1) * 100:.2f}")

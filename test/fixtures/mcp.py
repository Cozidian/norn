import json
import sys

for line in sys.stdin:
    message = json.loads(line)
    method = message["method"]
    if method == "initialize":
        result = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}}
    elif method == "notifications/initialized":
        continue
    elif method == "tools/list":
        result = {"tools": [{"name": "twice", "description": "Multiply by two", "inputSchema": {
            "type": "object", "required": ["n"], "properties": {"n": {"type": "integer"}}}}]}
    elif method == "tools/call":
        result = {"content": [{"type": "text", "text": str(2 * message["params"]["arguments"]["n"])}]}
    else:
        raise RuntimeError()
    print(json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": result}), flush=True)

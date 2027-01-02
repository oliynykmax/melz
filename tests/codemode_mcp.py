import json
import sys

for line in sys.stdin:
    request = json.loads(line)
    if "id" not in request:
        continue
    response = {"jsonrpc": "2.0", "id": request["id"]}
    match request["method"]:
        case "initialize":
            response["result"] = {
                "protocolVersion": "2024-11-05",
                "serverInfo": {"name": "fixture", "version": "1"},
                "capabilities": {"tools": {}, "resources": {}},
            }
        case "tools/list":
            response["result"] = {"tools": [{"name": "echo", "inputSchema": {"type": "object"}}]}
        case "tools/call" if request["params"]["name"] == "echo":
            response["result"] = request["params"]["arguments"]
        case "resources/list":
            response["result"] = {"resources": [{"uri": "fixture://hello", "name": "hello"}]}
        case "resources/read":
            response["result"] = {"uri": request["params"]["uri"], "text": "hello"}
        case _:
            response["error"] = {"code": -32601, "message": "fixture rejection"}
    print(json.dumps(response), flush=True)

"""Exercise the Debug app's Swift assistant with a local provider and MCP server."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Thread
from build_probe import build_probe

ROOT = Path(__file__).resolve().parents[1]


class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, body, content_type="application/json"):
        raw = body.encode()
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/chat/completions":
            if body["messages"][-1]["role"] == "tool":
                delta = {"content": "Finished"}
            else:
                args = {"server": "Fixture", "tool": "sample", "arguments": {"value": 7}}
                delta = {"tool_calls": [{"index": 0, "id": "same-call-id", "function": {
                    "name": "mcp_call_tool", "arguments": json.dumps(args)}}]}
            self.reply("data: " + json.dumps({"choices": [{"delta": delta}]}) + "\n\ndata: [DONE]\n\n", "text/event-stream")
            return

        method = body["method"]
        if method == "initialize":
            result = {"protocolVersion": "2025-03-26"}
        elif method == "notifications/initialized":
            self.reply("")
            return
        elif method == "tools/list":
            result = {"tools": [{"name": "sample", "annotations": {"readOnlyHint": True}}]}
        elif method == "tools/call":
            self.server.calls.append((self.path, body["params"]))
            result = {"content": [{"type": "text", "text": "7"}]}
        else:
            self.send_error(400)
            return
        self.reply(json.dumps({"jsonrpc": "2.0", "id": body["id"], "result": result}))


def main():
    subprocess.run([ROOT / "script/build_and_run.sh", "--build"], cwd=ROOT, check=True)
    with tempfile.TemporaryDirectory(prefix="sentlu-assistant-") as temp, ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
        server.calls = []
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            binary = build_probe(ROOT / "tests/Assistant.swift", temp)
            env = dict(os.environ, SENTLU_DATA_DIR=temp)
            subprocess.run([binary, f"http://127.0.0.1:{server.server_port}"], env=env, timeout=45, check=True)
            assert server.calls == [("/mcp", {"name": "sample", "arguments": {"value": 7}})], server.calls
            print("Assistant consent, conversation isolation and account file cleanup passed.")
        finally:
            server.shutdown()
            thread.join()


if __name__ == "__main__":
    main()

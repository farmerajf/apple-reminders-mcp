#!/usr/bin/env python3
"""Read-only checks for root and legacy MCP routes on a running server.

Usage: python3 test-root-routes.py --url http://127.0.0.1:3031
An optional MCP_TEST_TOKEN enables initialization and tool-discovery checks.
This script never reads calendar data, mutates events, or prints the token.
"""
import argparse
import json
import os
import urllib.error
import urllib.request


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--url", default="http://127.0.0.1:3031")
    base = parser.parse_args().url.rstrip("/")

    def request(path, message=None, token=None):
        headers = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream"}
        if token:
            headers["Authorization"] = "Bearer " + token
        req = urllib.request.Request(base + path, headers=headers,
            data=json.dumps(message).encode() if message is not None else None)
        try:
            response = urllib.request.urlopen(req, timeout=10)
        except urllib.error.HTTPError as error:
            response = error
        return response.code, response.headers, response.read()

    assert request("/health")[0] == 200, "Health check failed"
    initialize = {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
        "protocolVersion": "2024-11-05", "capabilities": {},
        "clientInfo": {"name": "route-regression-test", "version": "1"}}}
    token = os.environ.get("MCP_TEST_TOKEN")
    tool_names = []
    for path in ["/", "/mcp"]:
        for invalid in [None, "invalid-route-test-token"]:
            status, headers, _ = request(path, initialize, invalid)
            assert status == 401, f"{path}: expected 401, got {status}"
            assert "resource_metadata" in headers.get("WWW-Authenticate", ""), "Missing OAuth discovery challenge"
        print(f"PASS {path}: missing and invalid tokens rejected with OAuth discovery")
        if token:
            status, _, body = request(path, initialize, token)
            assert status == 200
            assert json.loads(body)["result"]["serverInfo"]["name"] == "apple-events"
            status, _, body = request(path, {"jsonrpc": "2.0", "id": 2, "method": "tools/list"}, token)
            assert status == 200
            names = [tool["name"] for tool in json.loads(body)["result"]["tools"]]
            assert names
            tool_names.append(names)
            print(f"PASS {path}: initialization and {len(names)} tools")
    if token:
        assert tool_names[0] == tool_names[1], "Aliases advertise different tools"
    else:
        print("Authenticated discovery not checked: MCP_TEST_TOKEN was not supplied.")


if __name__ == "__main__":
    main()

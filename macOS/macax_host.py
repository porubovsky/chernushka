"""Local MacAX adapter for Chernushka. Run with the MacAX venv, in isolated mode."""
import asyncio
import json
import os
from pathlib import Path
import sys
from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client
from mcp.server.fastmcp import FastMCP

root = Path.home() / ".local/share/macax"
allowed = {"status", "apps", "frame", "tree", "read_text", "set_text", "press", "click", "scroll", "drag"}


async def request(data):
    params = StdioServerParameters(command=sys.executable, args=["-I", str(root / "macax_mcp.py")])
    async with stdio_client(params) as io, ClientSession(*io) as client:
        await client.initialize()
        if data["name"] == "list":
            return [{"name": "macax_" + t.name, "description": t.description, "input_schema": t.inputSchema}
                    for t in (await client.list_tools()).tools if t.name in allowed]
        name = data["name"].removeprefix("macax_")
        if name not in allowed:
            raise ValueError("Unsupported tool")
        result = await client.call_tool(name, data["input"])
        if result.isError:
            raise RuntimeError("MacAX stopped")
        return result.structuredContent


if __name__ == "__main__":
    if sys.argv[1:] == ["serve"]:
        if os.getenv("CHERNUSHKA_MACAX") != "1":
            FastMCP("MacAX-disabled").run(transport="stdio")
        else:
            env = {"HOME": str(Path.home()), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"}
            os.execve(sys.executable, [sys.executable, "-I", str(root / "macax_mcp.py")], env)
    else:
        print(json.dumps(asyncio.run(asyncio.wait_for(request(json.load(sys.stdin)), 30)), ensure_ascii=False))

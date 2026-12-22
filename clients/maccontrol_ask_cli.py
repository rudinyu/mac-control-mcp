"""Example of a program of your own that shows MacControl's questions itself.

    python3 clients/maccontrol_ask_cli.py --server /path/to/mac-control-mcp mac_find '{"app": "Calculator", "role": "AXButton"}'

Calls one tool and prints its text. When MacControl asks whether the agent may use
an app, the question appears in this terminal. A desktop program does the same with
its own dialog: pass ``on_question`` to the session and return the chosen text.
Show it in a window of that program, not in a web page or another app: MacControl
keeps other agents only out of the app that started it.

The answer is read from the terminal, never from standard input, so an agent that
pipes text into this program cannot answer for the person.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_mcp_session import MacControlMCPSession, MCPQuestion


def printable(text: str) -> str:
    """Names of apps must not be able to control the terminal."""
    return "".join(character if character.isprintable() or character == "\n" else "?" for character in text)


def ask_in_terminal(question: MCPQuestion, terminal_path: str = "/dev/tty") -> str | None:
    try:
        terminal = open(terminal_path, "r+b", buffering=0)
    except OSError:
        # Nobody can see the question, so nobody answered it.
        return None
    with terminal:
        def show(text: str) -> None:
            terminal.write(text.encode("utf-8"))

        show(f"\n{printable(question.message)}\n\n")
        for number, choice in enumerate(question.choices, 1):
            show(f"  {number}. {printable(choice)}\n")
        while True:
            show(f"1-{len(question.choices)}, or Return to close: ")
            typed = bytearray()
            while not typed.endswith(b"\n"):
                byte = terminal.read(1)
                if not byte:
                    return None
                typed += byte
            answer = typed.decode("utf-8", errors="replace").strip()
            if not answer:
                return None
            if answer.isascii() and answer.isdigit() and 1 <= int(answer) <= len(question.choices):
                return question.choices[int(answer) - 1]


def main() -> int:
    parser = argparse.ArgumentParser(description="Call one MacControl tool and answer its questions in the terminal.")
    parser.add_argument("--server", required=True, help="path of mac-control-mcp")
    parser.add_argument("tool")
    parser.add_argument("arguments", nargs="?", default="{}", help="JSON object")
    options = parser.parse_args()
    try:
        arguments = json.loads(options.arguments)
    except json.JSONDecodeError:
        parser.error("arguments must be a JSON object")
    if not isinstance(arguments, dict):
        parser.error("arguments must be a JSON object")
    with MacControlMCPSession([options.server], on_question=ask_in_terminal) as session:
        result = session(options.tool, arguments)
    for item in result.get("content", []):
        print(item["text"] if item.get("type") == "text" else f"[{item.get('type')}]")
    return 1 if result.get("isError") else 0


if __name__ == "__main__":
    raise SystemExit(main())

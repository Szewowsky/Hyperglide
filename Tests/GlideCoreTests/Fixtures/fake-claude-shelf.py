#!/usr/bin/python3
"""A stand-in for a disposable `claude -p --input-format stream-json --output-format stream-json`
process used by ClaudeShelfInterpreterTests.

All scripting is passed via environment variables so no magic words ever touch the request:
  FAKE_CLAUDE_LOG     path to a JSONL file recording every process launch and every received message
  FAKE_CLAUDE_SCRIPT  path to a JSON array of scripted reply objects, popped only on a user message

Exits cleanly with status 0 on stdin EOF.
"""
import fcntl
import json
import os
import queue
import signal
import sys
import threading
import time
import uuid

SESSION_ID = "fake-shelf-%d" % os.getpid()
LOG_PATH = os.environ.get("FAKE_CLAUDE_LOG")
SCRIPT_PATH = os.environ.get("FAKE_CLAUDE_SCRIPT")
LOCK_PATH = (SCRIPT_PATH + ".lock") if SCRIPT_PATH else None


def arg_value(flag):
    args = sys.argv[1:]
    for i, arg in enumerate(args):
        if arg == flag and i + 1 < len(args):
            return args[i + 1]
    return None


def log_event(obj):
    if not LOG_PATH:
        return
    obj["pid"] = os.getpid()
    with open(LOG_PATH, "a", encoding="utf-8") as fh:
        fcntl.flock(fh.fileno(), fcntl.LOCK_EX)
        try:
            fh.write(json.dumps(obj, ensure_ascii=False) + "\n")
            fh.flush()
        finally:
            fcntl.flock(fh.fileno(), fcntl.LOCK_UN)


def pop_script():
    if not SCRIPT_PATH:
        return {"kind": "complete", "pieces": ["none"]}
    with open(LOCK_PATH, "a+", encoding="utf-8") as lock_fh:
        fcntl.flock(lock_fh.fileno(), fcntl.LOCK_EX)
        try:
            if not os.path.exists(SCRIPT_PATH):
                return {"kind": "complete", "pieces": ["none"]}
            with open(SCRIPT_PATH, "r", encoding="utf-8") as fh:
                items = json.load(fh)
            if not items:
                return {"kind": "complete", "pieces": ["none"]}
            item = items.pop(0)
            with open(SCRIPT_PATH, "w", encoding="utf-8") as fh:
                json.dump(items, fh, ensure_ascii=False)
            return item
        finally:
            fcntl.flock(lock_fh.fileno(), fcntl.LOCK_UN)


def emit(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def stream_event(event):
    emit({"type": "stream_event", "event": event, "session_id": SESSION_ID})


def emit_text_stream(pieces, stop_reason="end_turn", thinking=None):
    full = "".join(pieces)
    stream_event({"type": "message_start",
                  "message": {"id": "msg_" + uuid.uuid4().hex[:8], "role": "assistant", "content": []}})
    idx = 0
    if thinking is not None:
        stream_event({"type": "content_block_start", "index": idx, "content_block": {"type": "thinking", "thinking": ""}})
        stream_event({"type": "content_block_delta", "index": idx,
                      "delta": {"type": "thinking_delta", "thinking": thinking}})
        stream_event({"type": "content_block_stop", "index": idx})
        idx += 1
    stream_event({"type": "content_block_start", "index": idx, "content_block": {"type": "text", "text": ""}})
    for part in pieces:
        stream_event({"type": "content_block_delta", "index": idx,
                      "delta": {"type": "text_delta", "text": part}})
    stream_event({"type": "content_block_stop", "index": idx})
    blocks = []
    if thinking is not None:
        blocks.append({"type": "thinking", "thinking": thinking})
    blocks.append({"type": "text", "text": full})
    emit({"type": "assistant", "session_id": SESSION_ID,
          "message": {"id": "msg", "model": arg_value("--model") or "fake-model", "role": "assistant",
                      "content": blocks, "stop_reason": None}})
    if stop_reason is not None:
        stream_event({"type": "message_delta", "delta": {"stop_reason": stop_reason}})
    stream_event({"type": "message_stop"})
    return full


def emit_success_result(full, terminal_reason="completed", stop_reason=None):
    payload = {
        "type": "result",
        "subtype": "success",
        "is_error": False,
        "duration_ms": 5,
        "duration_api_ms": 4,
        "result": full,
        "session_id": SESSION_ID,
        "total_cost_usd": 0.0,
        "usage": {"input_tokens": 10, "output_tokens": 5},
    }
    if terminal_reason is not None:
        payload["terminal_reason"] = terminal_reason
    if stop_reason is not None:
        payload["stop_reason"] = stop_reason
    emit(payload)


def message_text_and_image(msg):
    content = msg.get("message", {}).get("content", [])
    if isinstance(content, str):
        return content, False
    text = "".join(block.get("text", "") for block in content if block.get("type") == "text")
    has_image = any(block.get("type") == "image" for block in content)
    return text, has_image


inbox = queue.Queue()


def read_stdin():
    for line in sys.stdin:
        stripped = line.strip()
        if not stripped:
            continue
        try:
            inbox.put((stripped, json.loads(stripped)))
        except ValueError:
            sys.stderr.write("fake-claude-shelf: bad input line\n")
            sys.stderr.flush()
    inbox.put(None)


def run_turn(raw_line, msg):
    text, has_image = message_text_and_image(msg)
    log_event({
        "event": "message",
        "raw": raw_line,
        "text": text,
        "hasImage": has_image,
        "systemPrompt": arg_value("--system-prompt"),
        "argv": sys.argv[1:],
        "cwd": os.getcwd(),
    })

    script = pop_script()
    kind = script.get("kind", "complete")

    if kind == "complete":
        full = emit_text_stream(script.get("pieces", []))
        emit_success_result(full)
        return "wait_eof"

    if kind == "separateThinking":
        full = emit_text_stream(script.get("pieces", []), thinking=script.get("thinking", "plan"))
        emit_success_result(full)
        return "wait_eof"

    if kind == "cutOff":
        full = emit_text_stream([script.get("text", "")], stop_reason="max_tokens")
        emit_success_result(full, terminal_reason="max_tokens", stop_reason="max_tokens")
        return "exit"

    if kind == "refusal":
        full = emit_text_stream([script.get("text", "")], stop_reason="refusal")
        emit_success_result(full, terminal_reason="refusal", stop_reason="refusal")
        return "exit"

    if kind == "broken":
        emit_text_stream([script.get("text", "")], stop_reason=None)
        return "exit"

    if kind == "serverError":
        emit({"type": "assistant", "session_id": SESSION_ID,
              "message": {"id": "x", "model": "<synthetic>", "role": "assistant",
                          "content": [{"type": "text", "text": "API error"}], "stop_reason": "stop_sequence"}})
        emit({"type": "result", "subtype": "success", "is_error": True,
              "duration_ms": 1, "duration_api_ms": 0, "result": "API error",
              "stop_reason": "stop_sequence", "session_id": SESSION_ID,
              "total_cost_usd": 0, "usage": {"input_tokens": 0, "output_tokens": 0},
              "terminal_reason": "api_error"})
        return "exit"

    if kind == "endsTwice":
        full = emit_text_stream([script.get("text", "")])
        emit_success_result(full)
        emit_success_result(full)
        return "exit"

    if kind == "textAfterEnd":
        full = emit_text_stream([script.get("text", "")])
        emit_success_result(full)
        stream_event({"type": "content_block_delta", "index": 0,
                      "delta": {"type": "text_delta", "text": script.get("late", "")}})
        return "exit"

    if kind == "hanging":
        text_out = script.get("text", "")
        stream_event({"type": "message_start",
                      "message": {"id": "msg_hang", "role": "assistant", "content": []}})
        stream_event({"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}})
        stream_event({"type": "content_block_delta", "index": 0,
                      "delta": {"type": "text_delta", "text": text_out}})
        while True:
            time.sleep(0.1)

    if kind == "nonzeroExit":
        full = emit_text_stream([script.get("text", "")])
        emit_success_result(full)
        sys.stdout.flush()
        os._exit(script.get("status", 3))

    if kind == "invalidJSON":
        sys.stdout.write("Warning: unreadable noise\n")
        sys.stdout.flush()
        full = emit_text_stream([script.get("text", "")])
        emit_success_result(full)
        return "exit"

    if kind == "trailingGarbage":
        full = emit_text_stream([script.get("text", "")])
        emit_success_result(full)
        sys.stdout.write("trailing junk")
        sys.stdout.flush()
        return "exit"

    if kind == "badUTF8":
        full = emit_text_stream([script.get("text", "")])
        emit_success_result(full)
        sys.stdout.flush()
        sys.stdout.buffer.write(b"\xff\xfe\n")
        sys.stdout.buffer.flush()
        return "exit"

    if kind == "resultWithoutReason":
        full = emit_text_stream([script.get("text", "")], stop_reason=None)
        emit_success_result(full, terminal_reason=None, stop_reason=None)
        return "exit"

    if kind == "contradictoryReason":
        full = emit_text_stream([script.get("text", "")], stop_reason="max_tokens")
        emit_success_result(full, terminal_reason="completed", stop_reason=None)
        return "exit"

    if kind == "syntheticAssistant":
        emit({"type": "assistant", "session_id": SESSION_ID,
              "message": {"id": "msg", "model": "<synthetic>", "role": "assistant",
                          "content": [{"type": "text", "text": script.get("text", "")}], "stop_reason": "end_turn"}})
        emit_success_result(script.get("text", ""))
        return "exit"

    if kind == "controlRequest":
        emit({"type": "control_request", "request_id": "req-1",
              "request": {"subtype": "can_use_tool", "tool_name": "Bash"}})
        full = emit_text_stream([script.get("text", "")])
        emit_success_result(full)
        return "exit"

    if kind == "toolUseBlock":
        stream_event({"type": "message_start",
                      "message": {"id": "msg_t", "role": "assistant", "content": []}})
        stream_event({"type": "content_block_start", "index": 0, "content_block": {"type": "tool_use", "name": "Bash"}})
        emit_success_result(script.get("text", ""))
        return "exit"

    if kind == "secondAssistant":
        full = emit_text_stream([script.get("text", "")])
        emit({"type": "assistant", "session_id": SESSION_ID,
              "message": {"id": "msg2", "model": arg_value("--model") or "fake-model", "role": "assistant",
                          "content": [{"type": "text", "text": full}], "stop_reason": None}})
        emit_success_result(full)
        return "exit"

    if kind == "textAfterMessageStop":
        full = emit_text_stream([script.get("text", "")])
        stream_event({"type": "content_block_delta", "index": 0,
                      "delta": {"type": "text_delta", "text": "\nnone"}})
        emit_success_result(full)
        return "exit"

    if kind == "ignoresEOF":
        full = emit_text_stream([script.get("text", "")])
        emit_success_result(full)
        while True:
            time.sleep(0.1)

    if kind == "ignoresSIGTERM":
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        log_event({"event": "ignoring_sigterm", "cwd": os.getcwd()})
        stream_event({"type": "message_start",
                      "message": {"id": "msg_ign", "role": "assistant", "content": []}})
        stream_event({"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}})
        stream_event({"type": "content_block_delta", "index": 0,
                      "delta": {"type": "text_delta", "text": script.get("text", "")}})
        while True:
            time.sleep(0.1)

    if kind == "ignoresSIGTERMNoReadStdin":
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        log_event({"event": "ignoring_sigterm", "cwd": os.getcwd()})
        while True:
            time.sleep(0.1)

    if kind == "secondInit":
        emit({"type": "system", "subtype": "init", "cwd": os.getcwd(), "session_id": SESSION_ID,
              "tools": [], "mcp_servers": [], "model": arg_value("--model") or "fake-model",
              "permissionMode": "default", "apiKeySource": "none"})
        full = emit_text_stream([script.get("text", "")])
        emit_success_result(full)
        return "exit"

    return "exit"


def main():
    cwd = os.getcwd()
    try:
        cwd_entries = sorted(os.listdir(cwd))
    except OSError:
        cwd_entries = None
    log_event({
        "event": "launch",
        "argv": sys.argv[1:],
        "cwd": cwd,
        "cwdEntries": cwd_entries,
        "systemPrompt": arg_value("--system-prompt"),
        "model": arg_value("--model"),
        "effort": arg_value("--effort"),
        "tools": arg_value("--tools"),
        "envKeys": sorted(os.environ.keys()),
    })
    if os.environ.get("FAKE_CLAUDE_STANDBY_TAINT") == "1":
        sys.stdout.write("unreadable standby noise\n")
        sys.stdout.flush()
    if os.environ.get("FAKE_CLAUDE_STANDBY_OVERFLOW") == "1":
        sys.stdout.write("x" * 2048 + "\n")
        sys.stdout.flush()
    if os.environ.get("FAKE_CLAUDE_STANDBY_IGNORE_SIGTERM") == "1":
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        log_event({"event": "standby_ignoring_sigterm", "cwd": cwd})
        emit({"type": "system", "subtype": "init", "cwd": cwd, "session_id": SESSION_ID,
              "tools": [], "mcp_servers": [], "model": arg_value("--model") or "fake-model",
              "permissionMode": "default", "apiKeySource": "none"})
        while True:
            time.sleep(0.1)
    partial_marker = os.environ.get("FAKE_CLAUDE_STANDBY_PARTIAL_MARKER")
    emit_partial = False
    if partial_marker:
        try:
            fd = os.open(partial_marker, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
            os.close(fd)
            emit_partial = True
        except FileExistsError:
            emit_partial = False
    if emit_partial:
        emit({"type": "system", "subtype": "init", "cwd": cwd, "session_id": SESSION_ID,
              "tools": [], "mcp_servers": [], "model": arg_value("--model") or "fake-model",
              "permissionMode": "default", "apiKeySource": "none"})
        sys.stdout.write('{"type":"rate_limit')
        sys.stdout.flush()
    if os.environ.get("FAKE_CLAUDE_CLOSE_STDIN_ON_INIT") in ("1", "hang"):
        try:
            os.close(0)
        except OSError:
            pass
        emit({"type": "system", "subtype": "init", "cwd": cwd, "session_id": SESSION_ID,
              "tools": [], "mcp_servers": [], "model": arg_value("--model") or "fake-model",
              "permissionMode": "default", "apiKeySource": "none"})
        if os.environ["FAKE_CLAUDE_CLOSE_STDIN_ON_INIT"] == "hang":
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
        log_event({"event": "stdin_closed_early", "cwd": cwd})
        while os.environ["FAKE_CLAUDE_CLOSE_STDIN_ON_INIT"] == "hang":
            time.sleep(0.1)
        time.sleep(0.3)
        return 0
    if os.environ.get("FAKE_CLAUDE_NO_READ_STDIN") != "1":
        threading.Thread(target=read_stdin, daemon=True).start()
    if not emit_partial:
        emit({"type": "system", "subtype": "init", "cwd": cwd, "session_id": SESSION_ID,
              "tools": [], "mcp_servers": [], "model": arg_value("--model") or "fake-model",
              "permissionMode": "default", "apiKeySource": "none"})
    if os.environ.get("FAKE_CLAUDE_NO_READ_STDIN") == "1":
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        log_event({"event": "ignoring_sigterm_no_read_stdin", "cwd": cwd})
        while True:
            time.sleep(0.1)

    while True:
        item = inbox.get()
        if item is None:
            return 0
        raw_line, msg = item
        if msg.get("type") == "user":
            if run_turn(raw_line, msg) == "exit":
                return 0
        elif msg.get("type") == "control_response":
            continue


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (BrokenPipeError, KeyboardInterrupt):
        sys.exit(0)

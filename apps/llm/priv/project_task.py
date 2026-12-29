"""Linux worker for one explicitly approved argv. This is not a sandbox."""
import json
import os
import re
import selectors
import signal
import subprocess
import sys
import time


LIMIT = 16384
KEEP = {"PATH", "HOME", "USER", "LANG", "LC_ALL", "DOTNET_ROOT", "JAVA_HOME",
        "CARGO_HOME", "RUSTUP_HOME", "VIRTUAL_ENV", "ASDF_DIR", "ASDF_DATA_DIR",
        "MIX_HOME", "HEX_HOME", "GOPATH", "GOROOT", "NVM_DIR", "PYENV_ROOT"}


def stop_group(pid):
    try:
        os.killpg(pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


def run(argv, seconds, control):
    env = {k: v for k, v in os.environ.items() if k in KEEP}
    env.update(NO_COLOR="1", GIT_TERMINAL_PROMPT="0", DOTNET_CLI_TELEMETRY_OPTOUT="1")
    start = time.monotonic()
    data = bytearray()
    count = 0
    reason = "exited"
    with selectors.DefaultSelector() as poll:
        poll.register(control, selectors.EVENT_READ, "cancel")
        child = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                 stderr=subprocess.STDOUT, env=env, start_new_session=True)
        try:
            poll.register(child.stdout, selectors.EVENT_READ, "output")
            while True:
                remaining = seconds - (time.monotonic() - start)
                if remaining <= 0:
                    reason = "timeout"
                    break
                events = poll.select(min(0.2, remaining))
                if any(key.data == "cancel" for key, _ in events):
                    reason = "cancelled"
                    break
                if events:
                    chunk = os.read(child.stdout.fileno(), 65536)
                    if chunk:
                        data.extend(chunk)
                        count += len(chunk)
                        del data[:-LIMIT]
                    else:
                        poll.unregister(child.stdout)
                if len(poll.get_map()) == 1 and child.poll() is not None:
                    break
        finally:
            stop_group(child.pid)
            child.wait()
            child.stdout.close()
    text = data.decode("utf-8", errors="replace")
    text = re.sub(r"(?i)(bearer\s+|(?:password|api[_-]?key|secret|token)\s*[:=]\s*)\S+",
                  r"\1[redacted]", text)
    return dict(exit_status=child.returncode, termination=reason, truncated=count > LIMIT,
                elapsed_ms=int((time.monotonic() - start) * 1000), output=text)


if __name__ == "__main__":
    try:
        result = run(sys.argv[2:], int(sys.argv[1]), sys.stdin.fileno())
    except (OSError, ValueError) as exc:
        result = dict(termination="launch_error", exit_status=None, output=str(exc)[:500])
    print(json.dumps(result, ensure_ascii=True), flush=True)

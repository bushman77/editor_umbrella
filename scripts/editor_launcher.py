"""Launch Phoenix with an optional local llama.cpp embedding child (Linux)."""
import http.client
import json
import math
import os
import signal
import subprocess
import sys
import time

env = os.environ
HOST = env.get("LLM_EMBEDDING_HOST", "127.0.0.1")
PORT = int(env.get("LLM_EMBEDDING_PORT", "8091"))
MODEL = env.get("LLM_EMBEDDING_MODEL", "jina-embeddings-v2-base-code")
DIM = int(env.get("LLM_EMBEDDING_DIMENSIONS", "768"))


def request(path, payload=None):
    conn = http.client.HTTPConnection(HOST, PORT, timeout=4)
    try:
        body = json.dumps(payload) if payload else None
        conn.request("POST" if payload else "GET", path, body,
                     {"Content-Type": "application/json"})
        response = conn.getresponse()
        if response.status == 503:
            raise TimeoutError("loading")
        if response.status != 200:
            raise ValueError(f"{path} HTTP {response.status}")
        return json.loads(response.read(1048576))
    finally:
        conn.close()


def probe():
    props = request("/props")
    if (props.get("model_alias") or props.get("model")) != MODEL:
        raise ValueError("wrong model on embedding port")
    result = request("/v1/embeddings", {"model": MODEL, "input": ["health probe"]})
    vector = result["data"][0]["embedding"]
    if not (isinstance(vector, list) and len(vector) == DIM and any(vector)
            and all(type(v) in (int, float) and math.isfinite(v) for v in vector)):
        raise ValueError("invalid embedding vector")


def stop(child):
    if child is not None and child.poll() is None:
        child.terminate()
        try:
            child.wait(timeout=6)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()


def ensure(children):
    if HOST not in ("127.0.0.1", "localhost", "::1"):
        raise ValueError("managed embeddings require loopback")
    deadline = time.monotonic() + 45
    first = True
    while time.monotonic() < deadline:
        if children and children[0].poll() is not None:
            raise RuntimeError("embedding process exited during startup")
        try:
            probe()
            print(f"Verified {MODEL} on {HOST}:{PORT} ({DIM} dimensions, "
                  f"{'managed' if children else 'external'})", flush=True)
            return
        except ConnectionRefusedError:
            if first:
                binary = env.get("LLAMA_SERVER_BIN") or os.path.expanduser("~/llama.cpp/build/bin/llama-server")
                model = env.get("LLM_EMBEDDING_MODEL_PATH") or os.path.expanduser(
                    "~/models/embeddings/jina-embeddings-v2-base-code-q8_0.gguf")
                if not os.path.isfile(model):
                    raise ValueError(f"missing model {model}")
                args = [binary, "-m", model, "--alias", MODEL, "--embedding", "--pooling", "mean",
                        "-ngl", env.get("LLM_EMBEDDING_GPU_LAYERS", "0"),
                        "-t", env.get("LLM_EMBEDDING_THREADS", "4"),
                        "-c", env.get("LLM_EMBEDDING_CONTEXT_SIZE", "2048"),
                        "--host", HOST, "--port", str(PORT)]
                safe = {k: env[k] for k in ("HOME", "PATH", "LD_LIBRARY_PATH", "CUDA_VISIBLE_DEVICES",
                                            "LANG", "TMPDIR") if k in env}
                children.append(subprocess.Popen(args, stdin=subprocess.DEVNULL,
                                                 start_new_session=True, env=safe))
        except TimeoutError:
            pass
        first = False
        time.sleep(0.4)
    raise TimeoutError("embedding startup timed out")


def main():
    if (env.get("LLM_EMBEDDINGS") not in ("1", "true")
            or env.get("LLM_EMBEDDING_MANAGED", "1") in ("0", "false")
            or env.get("LLM_EMBEDDING_PROVIDER", "llama_cpp") != "llama_cpp"):
        os.execlp("mix", "mix", "phx.server")
    children = []
    editor = None

    def shutdown(signum, frame):
        raise SystemExit(128 + signum)

    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, shutdown)
    try:
        try:
            ensure(children)
        except (OSError, ValueError, RuntimeError, http.client.HTTPException,
                KeyError, TypeError, IndexError, AttributeError, OverflowError) as error:
            stop(children[0] if children else None)
            env["LLM_EMBEDDINGS"] = "0"
            print(f"Embeddings unavailable ({error}). Starting without embeddings.", file=sys.stderr)
        editor = subprocess.Popen(["mix", "phx.server"], start_new_session=True)
        return editor.wait()
    finally:
        for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            signal.signal(sig, signal.SIG_IGN)
        stop(editor)
        stop(children[0] if children else None)


if __name__ == "__main__":
    sys.exit(main())

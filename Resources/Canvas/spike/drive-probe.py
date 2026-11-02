"""Fixture local-control pipe: fragmented request, bounded reply, no runtime Node."""
import subprocess, sys, json
from probe_result import validate_result
binary, assets, evidence = sys.argv[1:]
for request, expected in [(b"x"*4097, "frame_too_large"), (b"{\n", "invalid_request"),
                          (b'{"op":"probe"}', "incomplete_frame")]:
    p = subprocess.run([binary, assets, evidence], input=request, capture_output=True, timeout=10)
    assert p.returncode == 3, p.stderr
    assert json.loads(p.stdout.splitlines()[-1])["error"] == expected
p = subprocess.Popen([binary, assets, evidence], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
ready = json.loads(p.stdout.readline())
assert ready["transport"] == "ready" and ready["maxInflight"] == 1
# Deliberately split an incomplete JSON command across writes.
p.stdin.write(b'{"op":'); p.stdin.flush()
p.stdin.write(b'"probe"}\n'); p.stdin.flush(); p.stdin.close()
lines = []
for line in p.stdout:
    sys.stdout.buffer.write(line); sys.stdout.flush(); lines.append(line)
assert p.wait(timeout=100) == 0
reply = json.loads(lines[-1])
assert reply["status"] == "completed"
validate_result(reply['result'])

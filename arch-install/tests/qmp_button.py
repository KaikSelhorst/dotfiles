#!/usr/bin/env python3
"""Hold a mouse button in the QEMU guest through QMP: qmp_button.py <qmp.sock> <button> <seconds>"""
import json
import socket
import sys
import time

sock, button, hold = sys.argv[1], sys.argv[2], float(sys.argv[3])
s = socket.socket(socket.AF_UNIX)
s.connect(sock)
f = s.makefile("rw")
f.readline()
f.write(json.dumps({"execute": "qmp_capabilities"}) + "\n"); f.flush(); f.readline()
for down in (True, False):
    ev = {"type": "btn", "data": {"down": down, "button": button}}
    f.write(json.dumps({"execute": "input-send-event", "arguments": {"events": [ev]}}) + "\n"); f.flush()
    reply = json.loads(f.readline())
    if "error" in reply:
        sys.exit(reply["error"]["desc"])
    if down:
        time.sleep(hold)

#!/usr/bin/env python3
"""Exercise the add-on's heartbeat outside NVDA.

Drives the real TcpServerTransport on loopback with a client that goes silent
the way a phone in a dead spot does: connected as far as Windows knows, and
answering nothing. The time limits are shortened so it runs in a few seconds.

Run with: python tools/selftest_heartbeat.py
"""

import importlib
import sys
import time

import selftest_auth as auth
from selftest_auth import Handshake, check, response


def connect():
	shake = Handshake()
	shake.send({"auth": response(shake.nonce), "authScheme": "hmac-sha256"})
	assert shake.accepted()
	return shake


def waitForCount(server, count, limit):
	"""Seconds until `server` has `count` listeners, or None."""
	start = time.monotonic()
	while time.monotonic() - start < limit:
		if server.listenerCount == count:
			return time.monotonic() - start
		time.sleep(0.02)
	return None


def main():
	auth.installLogStub()
	sys.path.insert(0, str(auth.REPO_ROOT / "addon" / "globalPlugins" / "nvrs"))
	transport = importlib.import_module("transport")
	transport.CLIENT_SILENCE_SEC = 1.0
	transport.CLIENT_IDLE_SEC = 2.5
	transport.LIVENESS_CHECK_SEC = 0.1
	# Its own port: the add-on's SO_REUSEADDR lets two of these tests share one
	# without an error, and they then steal each other's connections.
	auth.PORT = 6897

	server = transport.TcpServerTransport(port=auth.PORT, secret=auth.SECRET, bindAddress=auth.HOST)
	gone = []
	seen = []
	server.onListenerDisconnected = lambda: gone.append(time.monotonic())
	server.onClientMessage = seen.append
	server.start()
	try:
		print("-- a client that answers")
		client = connect()
		client.send({"type": "ping"})
		check("a ping gets a pong", client._readLine().get("type"), "pong")
		check("and is not passed on to the plugin", seen, [])
		for _ in range(8):
			server.send({"type": "cancel"})
			client._readLine()
			client.send({"type": "ping"})
			client._readLine()
			time.sleep(0.2)
		check("stays connected while it confirms", server.listenerCount, 1)

		print("\n-- it goes silent while speech is being sent")
		server.send({"type": "cancel"})
		took = waitForCount(server, 0, 3)
		print("     (after %s s)" % took)
		check("dropped soon after the limit", took is not None and 0.8 < took < 1.8, True)
		check("and the plugin is told", len(gone), 1)
		client.close()

		print("\n-- it goes silent with nothing to say")
		client = connect()
		client.send({"type": "ping"})
		client._readLine()
		time.sleep(1.5)
		check("not dropped before the idle limit", server.listenerCount, 1)
		check("dropped after it", waitForCount(server, 0, 2.5) is not None, True)
		client.close()

		print("\n-- an older app, which never pings")
		client = connect()
		server.send({"type": "cancel"})
		time.sleep(3)
		check("is left alone", server.listenerCount, 1)
		client.close()
		check("until it closes", waitForCount(server, 0, 2) is not None, True)
	finally:
		server.stop()

	print("\n%s" % ("All checks passed" if not auth.failures else "FAILED: %s" % ", ".join(auth.failures)))
	return 1 if auth.failures else 0


if __name__ == "__main__":
	sys.exit(main())

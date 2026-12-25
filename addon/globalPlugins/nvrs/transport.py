# NVRS: Non-Visual Remote Speech - transport layer.
# Part of the NVRS add-on. Stdlib only: NVDA add-ons cannot install packages.

import hashlib
import hmac
import json
import queue
import secrets
import select
import socket
import threading
import time

from logHandler import log

#: How the app proves it knows the shared secret: hex HMAC-SHA256 over the
#: challenge nonce, keyed with the secret. Named on the wire so a future
#: scheme can be added without guessing what a response means.
AUTH_SCHEME = "hmac-sha256"
#: Bytes of randomness in the challenge, as hex.
NONCE_BYTES = 32
#: Whether a client may still authenticate by sending the secret itself.
#:
#: Off since every released app answers the challenge (0.1.0 b3, October
#: 2026): while this was on, an eavesdropper could wait for an old app and
#: learn the secret. The protocol version stays at 1 on purpose. Raising the
#: minimum would also refuse the protocol 1 apps that do answer the challenge;
#: one that doesn't is refused at the handshake, with the reason.
ALLOW_LEGACY_PLAINTEXT_AUTH = False

AUTH_TIMEOUT_SEC = 10
CLIENT_QUEUE_SIZE = 256
BIND_RETRY_SEC = 10
#: Control messages from the app are tiny; anything longer is junk or an
#: attempt to make us buffer without bound.
MAX_CLIENT_LINE_BYTES = 4096

#: How long a client that sends pings may leave us unanswered after we sent it
#: something. It confirms at once (PROTOCOL.md, "Heartbeat"), so this much
#: silence means it is gone. That matters most while the PC's own speech is
#: muted: until the client is dropped, nobody hears anything.
CLIENT_SILENCE_SEC = 3
#: Same with nothing sent, when only the client's idle ping (every 10 s) is due.
CLIENT_IDLE_SEC = 35
#: How often the above is checked.
LIVENESS_CHECK_SEC = 0.5


#: Wire-protocol version. Bumped ONLY for breaking changes -- a removed or
#: redefined field, or a change to the framing. Additive changes (a new field, a
#: new control message "type") must NOT bump it, because both ends ignore what they
#: do not recognise; that rule is what keeps this number stable enough to be worth
#: checking at all.
PROTOCOL_VERSION = 1
#: Oldest peer protocol this add-on still speaks.
MIN_PROTOCOL_VERSION = 1


class SpeechTransport:
	"""Abstract transport carrying NVRS messages to listeners.

	The rest of the add-on only talks to this interface, so a relay
	transport (e.g. WSS through a VPS) can be dropped in later.
	"""

	#: Called with no arguments from an arbitrary thread whenever a new
	#: listener completes its handshake; the plugin uses it to send the
	#: current synthConfig greeting.
	onListenerConnected = None

	#: Called with no arguments from an arbitrary thread whenever a
	#: listener goes away; check `listenerCount` for how many are left.
	onListenerDisconnected = None

	#: Called with one decoded dict from an arbitrary thread for every
	#: control message a listener sends us after the handshake.
	onClientMessage = None
	#: Called with a human-readable reason when a peer is refused for speaking
	#: an incompatible protocol. The transport has no business talking to the
	#: user, but the user is the only one who can fix it -- so it hands the
	#: message up to the plugin, which reports it through NVDA.
	onProtocolMismatch = None


	def start(self):
		raise NotImplementedError

	def stop(self):
		raise NotImplementedError

	def send(self, message):
		"""Queue a JSON-serializable dict for delivery. Never blocks."""
		raise NotImplementedError

	@property
	def isRunning(self):
		raise NotImplementedError

	@property
	def listenerCount(self):
		"""Number of listeners currently past the handshake."""
		raise NotImplementedError


class _Client:
	def __init__(self, sock, addr):
		self.sock = sock
		self.addr = addr
		self.queue = queue.Queue(maxsize=CLIENT_QUEUE_SIZE)
		self.closed = threading.Event()
		#: Set by the first ping. A client that never sends one is an older app,
		#: whose silence proves nothing; TCP keepalive has to notice that one.
		self.pings = False
		self.lastHeard = time.monotonic()
		#: When we first sent something the client has not reacted to yet.
		self.unansweredSince = None

	def noteSent(self):
		if self.unansweredSince is None:
			self.unansweredSince = time.monotonic()

	def noteHeard(self):
		self.lastHeard = time.monotonic()
		self.unansweredSince = None

	def isGone(self):
		if not self.pings:
			return False
		now = time.monotonic()
		unanswered = self.unansweredSince
		if unanswered is not None and now - unanswered > CLIENT_SILENCE_SEC:
			return True
		return now - self.lastHeard > CLIENT_IDLE_SEC

	def enqueue(self, data):
		# Live mirror: when the phone can't keep up, drop the oldest
		# utterance rather than blocking NVDA or growing without bound.
		while True:
			try:
				self.queue.put_nowait(data)
				return
			except queue.Full:
				try:
					self.queue.get_nowait()
				except queue.Empty:
					pass

	def close(self):
		if not self.closed.is_set():
			self.closed.set()
			try:
				self.sock.shutdown(socket.SHUT_RDWR)
			except OSError:
				pass
			try:
				self.sock.close()
			except OSError:
				pass
			# Wake the sender now. It is what reports the client gone, and that
			# is what gives the PC its own speech back.
			self.enqueue(None)


class TcpServerTransport(SpeechTransport):
	"""Listens for NVRS app connections on a TCP port, speaking NDJSON.

	Binds every interface by default, so the app can reach the PC over
	Tailscale, Wi-Fi or Ethernet -- whichever the two happen to share --
	rather than only over a tailnet. The shared secret is what guards the
	port; note that the stream itself is plaintext, so an untrusted network
	is a reason to keep using Tailscale, not a reason to bind narrowly.

	`bindAddress` narrows that for callers who want it (a test can pass
	"127.0.0.1" to stay off the network entirely).

	First line from the client must be {"auth": "<secret>"}; anything else
	closes the connection.
	"""

	#: The reply to a ping. Not itself something the client has to confirm.
	_PONG = b'{"type":"pong"}\n'

	def __init__(self, port, secret, bindAddress="0.0.0.0"):
		self._port = port
		self._secret = secret
		self._bindAddress = bindAddress
		self._clients = []
		self._clientsLock = threading.Lock()
		self._stopping = threading.Event()
		self._serverSock = None
		self._acceptThread = None

	@property
	def isRunning(self):
		return self._acceptThread is not None and self._acceptThread.is_alive()

	@property
	def listenerCount(self):
		with self._clientsLock:
			return len(self._clients)

	def start(self):
		self._stopping.clear()
		self._acceptThread = threading.Thread(
			target=self._acceptLoop, name="NVRS-accept", daemon=True
		)
		self._acceptThread.start()

	def stop(self):
		self._stopping.set()
		sock = self._serverSock
		self._serverSock = None
		if sock:
			try:
				sock.close()
			except OSError:
				pass
		with self._clientsLock:
			clients = list(self._clients)
			self._clients.clear()
		for client in clients:
			client.close()

	def send(self, message):
		try:
			data = (json.dumps(message, separators=(",", ":"), ensure_ascii=False) + "\n").encode(
				"utf-8"
			)
		except (TypeError, ValueError):
			log.error("NVRS: unserializable message dropped", exc_info=True)
			return
		with self._clientsLock:
			clients = list(self._clients)
		for client in clients:
			client.enqueue(data)

	def _acceptLoop(self):
		bindAddr = self._bindAddress
		while not self._stopping.is_set():
			try:
				serverSock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
				# Other components in the NVDA process may set a global
				# socket.setdefaulttimeout; force blocking mode so accept()
				# doesn't spuriously time out.
				serverSock.settimeout(None)
				serverSock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
				serverSock.bind((bindAddr, self._port))
				serverSock.listen(2)
			except OSError:
				# Almost always the port already being in use. Worth a real
				# warning: nothing else tells the user why the app cannot
				# connect, and the retry alone is silent.
				log.error(
					"NVRS: could not listen on %s:%d (port in use?); retrying in %ds"
					% (bindAddr, self._port, BIND_RETRY_SEC),
					exc_info=True,
				)
				try:
					serverSock.close()
				except OSError:
					pass
				self._stopping.wait(BIND_RETRY_SEC)
				continue
			self._serverSock = serverSock
			log.info("NVRS: listening on %s:%d" % (bindAddr, self._port))
			try:
				while not self._stopping.is_set():
					try:
						clientSock, addr = serverSock.accept()
					except socket.timeout:
						# Defensive: keep accepting on the same socket.
						continue
					clientSock.settimeout(None)
					threading.Thread(
						target=self._handshakeAndServe,
						args=(clientSock, addr),
						name="NVRS-client-%s" % (addr[0],),
						daemon=True,
					).start()
			except OSError:
				# Server socket closed by stop(), or the listener failed;
				# loop re-binds unless we are stopping.
				try:
					serverSock.close()
				except OSError:
					pass
				continue

	def _handshakeAndServe(self, sock, addr):
		client = _Client(sock, addr)
		try:
			sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
			self._enableKeepalive(sock)
			# Challenge first, so the app can prove it knows the secret instead
			# of sending it. Fresh per connection: a recorded response is worth
			# nothing on the next one. An app that predates this ignores the
			# unrecognised "type" and sends the old handshake.
			nonce = secrets.token_hex(NONCE_BYTES)
			self._sendLine(sock, {"type": "challenge", "nonce": nonce, "scheme": AUTH_SCHEME})
			payload = self._authenticate(sock, nonce, addr)
			if payload is None:
				log.warning("NVRS: rejected connection from %s (bad auth)" % (addr[0],))
				client.close()
				return
			refusal = self._protocolRefusal(payload)
			if refusal is not None:
				# Say why, THEN close. A silent close is indistinguishable from a
				# wrong secret, a firewall, or Tailscale being down, and the user
				# would go looking at the wrong problem entirely.
				self._sendLine(sock, {"type": "error", "code": "protocol", "message": refusal})
				log.warning("NVRS: refused %s -- %s" % (addr[0], refusal))
				client.close()
				callback = self.onProtocolMismatch
				if callback:
					try:
						callback(refusal)
					except Exception:
						log.error("NVRS: onProtocolMismatch failed", exc_info=True)
				return
			# Before anything else, so a version-aware app knows what it is talking
			# to. An older app ignores an unrecognised "type" and is unaffected.
			self._sendLine(sock, {
				"type": "hello",
				"protocol": PROTOCOL_VERSION,
				"minProtocol": MIN_PROTOCOL_VERSION,
				"server": "NVRS add-on",
			})
		except OSError:
			client.close()
			return
		log.info("NVRS: client connected from %s" % (addr[0],))
		with self._clientsLock:
			self._clients.append(client)
		threading.Thread(
			target=self._readerLoop, args=(client,), name="NVRS-reader", daemon=True
		).start()
		callback = self.onListenerConnected
		if callback:
			try:
				callback()
			except Exception:
				log.error("NVRS: onListenerConnected failed", exc_info=True)
		try:
			self._senderLoop(client)
		finally:
			with self._clientsLock:
				if client in self._clients:
					self._clients.remove(client)
			client.close()
			log.info("NVRS: client %s disconnected" % (addr[0],))
			callback = self.onListenerDisconnected
			if callback:
				try:
					callback()
				except Exception:
					log.error("NVRS: onListenerDisconnected failed", exc_info=True)

	def _enableKeepalive(self, sock):
		"""Have Windows notice a client that vanished without closing, in about
		half a minute. Off unless asked for. Covers the apps that send no pings."""
		try:
			sock.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
			sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPIDLE, 15)
			sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPINTVL, 5)
			sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPCNT, 3)
		except (AttributeError, OSError):
			log.debugWarning("NVRS: could not fully set up TCP keepalive", exc_info=True)

	def _authenticate(self, sock, nonce, addr):
		"""Read the handshake line. Returns the parsed payload, or None if the
		secret is wrong or the line is unusable."""
		if not self._secret:
			# No secret configured: refuse everything rather than stream openly.
			return None
		sock.settimeout(AUTH_TIMEOUT_SEC)
		line = b""
		while b"\n" not in line:
			if len(line) > 4096:
				return None
			chunk = sock.recv(1024)
			if not chunk:
				return None
			line += chunk
		sock.settimeout(None)
		try:
			payload = json.loads(line.split(b"\n", 1)[0].decode("utf-8"))
			supplied = payload.get("auth", "")
		except (ValueError, AttributeError, UnicodeDecodeError):
			return None
		if not isinstance(supplied, str) or not isinstance(payload, dict):
			return None
		scheme = payload.get("authScheme")
		if scheme == AUTH_SCHEME:
			expected = self._expectedResponse(nonce)
			# Hex, so case is not meaningful; do not fail a client over it.
			if not hmac.compare_digest(supplied.strip().lower(), expected):
				return None
		elif scheme is None:
			# The pre-challenge handshake: the secret itself, in the clear.
			if not ALLOW_LEGACY_PLAINTEXT_AUTH:
				log.warning(
					"NVRS: %s sent the secret in the clear; that handshake is no "
					"longer accepted. Update the app." % (addr[0],)
				)
				self._sendLine(sock, {
					"type": "error",
					"code": "auth",
					"message": "This app is too old for the NVRS add-on on your PC. "
					"Update the app from TestFlight.",
				})
				return None
			if not hmac.compare_digest(supplied.encode("utf-8"), self._secret.encode("utf-8")):
				return None
			log.warning(
				"NVRS: %s authenticated by sending the secret in the clear -- "
				"anyone watching the network now has it. Update the app." % (addr[0],)
			)
		else:
			log.warning("NVRS: %s asked for unknown auth scheme %r" % (addr[0], scheme))
			return None
		return payload

	def _expectedResponse(self, nonce):
		"""The response we expect for `nonce`: lowercase hex HMAC-SHA256 over the
		nonce's ASCII, keyed with the shared secret's UTF-8.

		Hashing the nonce *as sent* rather than its decoded bytes is deliberate:
		it removes the hex-decoding step that both ends would otherwise have to
		agree on, which is a classic source of two peers quietly deriving
		different keys.
		"""
		return hmac.new(
			self._secret.encode("utf-8"), nonce.encode("ascii"), hashlib.sha256
		).hexdigest()

	def _sendLine(self, sock, message):
		"""One NDJSON line straight down the socket, outside the sender queue --
		used for the hello and for refusals, which must be ordered before anything
		else and must survive the client never being enqueued."""
		try:
			text = json.dumps(message, separators=(",", ":"), ensure_ascii=False) + "\n"
			sock.sendall(text.encode("utf-8"))
		except OSError:
			pass

	def _protocolRefusal(self, payload):
		"""None if the peer is compatible, else a message naming which half is out
		of date. A handshake with no "protocol" key predates versioning entirely and
		is treated as protocol 1 -- without that, the first version-aware add-on
		would refuse every app already installed."""
		peer = payload.get("protocol", 1)
		peerMin = payload.get("minProtocol", peer)
		if not isinstance(peer, int) or not isinstance(peerMin, int):
			return "The NVRS app sent a handshake this add-on could not read."
		if peer < MIN_PROTOCOL_VERSION:
			return (
				"The NVRS app on your device is too old for this add-on (app speaks "
				"protocol %d, this add-on needs at least %d). Update the app from "
				"TestFlight." % (peer, MIN_PROTOCOL_VERSION)
			)
		if peerMin > PROTOCOL_VERSION:
			return (
				"This NVRS add-on is too old for the app on your device (add-on speaks "
				"protocol %d, the app needs at least %d). Update the add-on from "
				"github.com/jonathans859/NVRS/releases." % (PROTOCOL_VERSION, peerMin)
			)
		return None

	def _senderLoop(self, client):
		sent = 0
		while not (self._stopping.is_set() or client.closed.is_set()):
			try:
				data = client.queue.get(timeout=1)
			except queue.Empty:
				continue
			if data is None:
				# Only a wake-up, from close(): the loop condition ends this.
				continue
			if data is not self._PONG:
				client.noteSent()
			try:
				client.sock.sendall(data)
			except OSError:
				log.info(
					"NVRS: send to %s failed after %d messages" % (client.addr[0], sent),
					exc_info=True,
				)
				return
			sent += 1
			if sent == 1:
				log.info(
					"NVRS: first payload (%d bytes) delivered to %s" % (len(data), client.addr[0])
				)
			elif sent % 100 == 0:
				log.debug("NVRS: %d messages delivered to %s" % (sent, client.addr[0]))

	def _readerLoop(self, client):
		# Reading is how we notice a clean disconnect promptly, and how the
		# app sends us control messages (NDJSON, same shape as our own).
		buf = b""
		while not client.closed.is_set():
			try:
				readable = select.select([client.sock], [], [], LIVENESS_CHECK_SEC)[0]
				chunk = client.sock.recv(4096) if readable else None
			except (OSError, ValueError):
				# ValueError: closed under us, so there is no descriptor to wait on.
				break
			if chunk is None:
				if client.isGone():
					log.info("NVRS: client %s stopped answering; dropping it" % (client.addr[0],))
					break
				continue
			if not chunk:
				break
			client.noteHeard()
			buf += chunk
			while b"\n" in buf:
				line, buf = buf.split(b"\n", 1)
				self._dispatchClientLine(client, line)
			if len(buf) > MAX_CLIENT_LINE_BYTES:
				log.warning("NVRS: oversized line from %s; dropping client" % (client.addr[0],))
				break
		client.close()

	def _dispatchClientLine(self, client, line):
		line = line.strip()
		if not line:
			return
		try:
			message = json.loads(line.decode("utf-8"))
		except (ValueError, UnicodeDecodeError):
			log.debugWarning("NVRS: unparseable line from client", exc_info=True)
			return
		if not isinstance(message, dict):
			return
		if message.get("type") == "ping":
			# Through the queue, like everything else: only the sender thread
			# writes to the socket. Not worth telling the plugin about.
			client.pings = True
			client.enqueue(self._PONG)
			return
		callback = self.onClientMessage
		if callback:
			try:
				callback(message)
			except Exception:
				log.error("NVRS: onClientMessage failed", exc_info=True)

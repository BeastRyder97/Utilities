
import errno
import itertools
import os
import select
import socket
import socketserver
import struct
import threading
import time
import traceback


# ============================================================
# CONFIGURATION
# ============================================================

SOCKS_HOST = "127.0.0.1"
SOCKS_PORT = 1055

MYSQL_HOST = os.environ["MYSQL_TAILSCALE_HOST"]
MYSQL_PORT = 3306

LOCAL_HOST = "127.0.0.1"
LOCAL_PORT = 13306

CONNECT_TIMEOUT = 15
SOCKS_TIMEOUT = 20
HANDSHAKE_TIMEOUT = 30

BUFFER_SIZE = 65536

CONNECTION_IDS = itertools.count(1)
LOG_LOCK = threading.Lock()


# ============================================================
# LOGGING
# ============================================================

def log(connection_id, message):

    timestamp = time.strftime(
        "%Y-%m-%d %H:%M:%S",
        time.gmtime()
    )

    with LOG_LOCK:
        print(
            f"[{timestamp} UTC] "
            f"[MySQL Bridge #{connection_id}] "
            f"{message}",
            flush=True
        )


# ============================================================
# SOCKET HELPERS
# ============================================================

def receive_exact(sock, length):

    data = bytearray()

    while len(data) < length:

        chunk = sock.recv(
            length - len(data)
        )

        if not chunk:
            raise ConnectionError(
                "Connection closed during SOCKS5 negotiation"
            )

        data.extend(chunk)

    return bytes(data)


def shutdown_write(sock):

    try:
        sock.shutdown(socket.SHUT_WR)
    except OSError:
        pass


# ============================================================
# CONNECT THROUGH TAILSCALE SOCKS5
# ============================================================

def connect_through_tailscale(connection_id):

    log(
        connection_id,
        "Connecting to Tailscale SOCKS5..."
    )

    remote = socket.create_connection(
        (SOCKS_HOST, SOCKS_PORT),
        timeout=CONNECT_TIMEOUT
    )

    try:

        remote.settimeout(SOCKS_TIMEOUT)

        # SOCKS5 greeting: one method, no authentication.
        remote.sendall(
            b"\x05\x01\x00"
        )

        response = receive_exact(
            remote,
            2
        )

        if response != b"\x05\x00":
            raise ConnectionError(
                "SOCKS5 authentication negotiation failed"
            )

        # Validate target IPv4 address.
        address = socket.inet_aton(
            MYSQL_HOST
        )

        # SOCKS5 CONNECT request.
        request = (
            b"\x05\x01\x00\x01"
            + address
            + struct.pack(
                "!H",
                MYSQL_PORT
            )
        )

        remote.sendall(request)

        response = receive_exact(
            remote,
            4
        )

        if response[0] != 5:
            raise ConnectionError(
                "Invalid SOCKS5 protocol version"
            )

        if response[1] != 0:
            raise ConnectionError(
                "SOCKS5 CONNECT failed with code "
                + str(response[1])
            )

        address_type = response[3]

        if address_type == 1:

            receive_exact(
                remote,
                4
            )

        elif address_type == 3:

            length = receive_exact(
                remote,
                1
            )[0]

            receive_exact(
                remote,
                length
            )

        elif address_type == 4:

            receive_exact(
                remote,
                16
            )

        else:
            raise ConnectionError(
                "Invalid SOCKS5 address type"
            )

        receive_exact(
            remote,
            2
        )

        log(
            connection_id,
            "Connected to Windows MySQL through Tailscale"
        )

        # Disable Nagle's algorithm for low-latency forwarding.
        remote.setsockopt(
            socket.IPPROTO_TCP,
            socket.TCP_NODELAY,
            1
        )

        remote.settimeout(None)

        return remote

    except Exception:

        remote.close()
        raise


# ============================================================
# TCP PROXY
# ============================================================

class ProxyHandler(socketserver.BaseRequestHandler):

    def handle(self):

        connection_id = next(
            CONNECTION_IDS
        )

        started_at = time.monotonic()

        client = self.request
        remote = None

        stage = "initializing"

        try:

            client.setsockopt(
                socket.IPPROTO_TCP,
                socket.TCP_NODELAY,
                1
            )

            # Avoid indefinite waits before the
            # MySQL handshake has completed.
            client.settimeout(
                HANDSHAKE_TIMEOUT
            )

            stage = "connecting to Tailscale"

            remote = connect_through_tailscale(
                connection_id
            )

            stage = "forwarding"

            client.settimeout(None)

            sockets = [
                client,
                remote
            ]

            readable_sockets = set(sockets)

            bytes_to_mysql = 0
            bytes_from_mysql = 0

            while readable_sockets:

                readable, _, _ = select.select(
                    list(readable_sockets),
                    [],
                    [],
                    60
                )

                if not readable:
                    continue

                for source in readable:

                    data = source.recv(
                        BUFFER_SIZE
                    )

                    target = (
                        remote
                        if source is client
                        else client
                    )

                    if not data:

                        readable_sockets.discard(
                            source
                        )

                        shutdown_write(
                            target
                        )

                        continue

                    target.sendall(
                        data
                    )

                    if source is client:
                        bytes_to_mysql += len(data)
                    else:
                        bytes_from_mysql += len(data)

            elapsed = (
                time.monotonic()
                - started_at
            )

            log(
                connection_id,
                "Connection closed normally. "
                f"Duration={elapsed:.1f}s, "
                f"to_mysql={bytes_to_mysql} bytes, "
                f"from_mysql={bytes_from_mysql} bytes"
            )

        except (
            ConnectionResetError,
            BrokenPipeError
        ) as error:

            log(
                connection_id,
                f"Connection reset during {stage}: "
                f"{error!r}"
            )

        except socket.timeout as error:

            log(
                connection_id,
                f"Timeout during {stage}: "
                f"{error!r}"
            )

        except Exception as error:

            log(
                connection_id,
                f"Unexpected error during {stage}: "
                f"{error!r}"
            )

            traceback.print_exc()

        finally:

            if remote is not None:

                try:
                    remote.close()
                except OSError:
                    pass

            try:
                client.close()
            except OSError:
                pass


# ============================================================
# TCP SERVER
# ============================================================

class ProxyServer(
    socketserver.ThreadingTCPServer
):

    allow_reuse_address = True
    daemon_threads = True

    request_queue_size = 128


# ============================================================
# MAIN
# ============================================================

if __name__ == "__main__":

    print(
        "MySQL Tailscale bridge starting...",
        flush=True
    )

    print(
        f"Listening on {LOCAL_HOST}:{LOCAL_PORT}",
        flush=True
    )

    print(
        f"Forwarding to {MYSQL_HOST}:{MYSQL_PORT} "
        f"through SOCKS5 {SOCKS_HOST}:{SOCKS_PORT}",
        flush=True
    )

    with ProxyServer(
        (LOCAL_HOST, LOCAL_PORT),
        ProxyHandler
    ) as server:

        print(
            "MySQL bridge ready.",
            flush=True
        )

        server.serve_forever(
            poll_interval=0.5
        )

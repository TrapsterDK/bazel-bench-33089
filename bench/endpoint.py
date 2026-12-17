#!/usr/bin/env python3
"""A grpcs:// remote cache endpoint that stops answering on SIGUSR1.

  endpoint.py --port P --upstream HOST:PORT --cert C --key K

Terminates TLS with C/K and forwards HTTP/2 to a plaintext gRPC cache (bazel-remote) until SIGUSR1
arrives. Then it hangs: open connections stay open and answer HTTP/2 PINGs, but nothing else gets
through, like a proxy whose backend stopped answering, and new connections never get a TLS
ServerHello. Calls then fail with DEADLINE_EXCEEDED after --remote_timeout.

Each connection is logged to stderr with a timestamp.
"""
import argparse
import asyncio
import signal
import ssl
import sys
import time

T0 = time.monotonic()
PREFACE = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
PING, ACK = 6, 1


def log(msg):
    print(f"[endpoint +{time.monotonic() - T0:7.2f}s] {msg}", file=sys.stderr, flush=True)


async def frames(reader, preface):
    """Yields the client preface (if any) and then whole HTTP/2 frames, until EOF."""
    try:
        if preface:
            yield await reader.readexactly(len(preface))
        while True:
            head = await reader.readexactly(9)
            yield head + await reader.readexactly(int.from_bytes(head[:3]))
    except (asyncio.IncompleteReadError, ConnectionError, OSError):
        return


class Endpoint:
    def __init__(self, upstream, tls):
        self.upstream = upstream
        self.tls = tls
        self.stalling = False
        self.count = 0
        self.pings = 0

    def stall(self):
        if not self.stalling:
            self.stalling = True
            log("now hanging")

    async def handle(self, reader, writer):
        try:
            await self._handle(reader, writer)
        except Exception as e:
            # An unexpected error would otherwise leave the connection open with no ServerHello,
            # which looks to Bazel exactly like the hang this endpoint simulates.
            log(f"handler error: {e!r}")
            writer.transport.abort()

    async def _handle(self, reader, writer):
        self.count += 1
        n = self.count
        if self.stalling:
            log(f"conn {n}: accepted, hanging (no TLS ServerHello will be sent)")
            try:
                while await reader.read(65536):
                    pass
            except (ConnectionError, OSError):
                pass
            writer.close()
            return
        try:
            await writer.start_tls(self.tls)
        except (ssl.SSLError, ConnectionError, OSError) as e:
            log(f"conn {n}: TLS handshake failed: {e!r}")
            writer.close()
            return
        up_reader, up_writer = await asyncio.open_connection(*self.upstream)
        log(f"conn {n}: forwarding")

        async def pipe(src, dst, from_client):
            # Whole frames only, so a PING ACK written while hanging never splits another frame.
            # The client preface can't be taken for a PING: its fourth byte is a space.
            async for f in frames(src, PREFACE if from_client else b""):
                if not self.stalling:
                    dst.write(f)
                    await dst.drain()
                elif from_client and f[3] == PING and not f[4] & ACK:
                    writer.write(f[:4] + bytes([ACK]) + f[5:])
                    self.pings += 1
            dst.transport.abort()

        await asyncio.gather(pipe(reader, up_writer, True), pipe(up_reader, writer, False))
        log(f"conn {n}: closed")


async def main():
    p = argparse.ArgumentParser()
    p.add_argument("--port", type=int, required=True)
    p.add_argument("--upstream", required=True, help="HOST:PORT of a plaintext gRPC cache")
    p.add_argument("--cert", required=True, help="TLS certificate (PEM)")
    p.add_argument("--key", required=True, help="TLS private key (PEM)")
    a = p.parse_args()
    host, _, port = a.upstream.rpartition(":")
    tls = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
    tls.load_cert_chain(a.cert, a.key)
    tls.set_alpn_protocols(["h2"])
    ep = Endpoint((host, int(port)), tls)
    asyncio.get_running_loop().add_signal_handler(signal.SIGUSR1, ep.stall)
    server = await asyncio.start_server(ep.handle, "127.0.0.1", a.port)
    log(f"listening on 127.0.0.1:{a.port}, forwarding to {a.upstream}")
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    asyncio.run(main())

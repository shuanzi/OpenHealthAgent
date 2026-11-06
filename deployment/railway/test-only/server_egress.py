"""Start the real server entry point with a Python socket tripwire for RW1."""

import os
import runpy
import socket
import sys


def restrict_network(event, args):
    if event == "socket.bind":
        sock, address = args
        if isinstance(address, tuple) and address[1] == int(
            os.environ["HEALTH_SERVER_INTERNAL_PORT"]
        ):
            # The second Compose bridge exists only to publish 8080 on the host.
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, b"private0")
    if event in {
        "socket.connect",
        "socket.sendto",
        "socket.sendmsg",
        "socket.getaddrinfo",
    }:
        print("rw1-unexpected-egress", file=sys.stderr, flush=True)
        raise PermissionError("synthetic server egress denied")


sys.addaudithook(restrict_network)
if __name__ == "__main__":
    runpy.run_module("health_server.railway_runtime", run_name="__main__")

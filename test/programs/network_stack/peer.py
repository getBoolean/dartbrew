"""Prove that the Dart shelf endpoint is reachable from a separate host."""

import argparse
import http.client
import ipaddress
import secrets
import time


def request(address, method, path, nonce):
    connection = http.client.HTTPConnection(address, 17527, timeout=5)
    try:
        connection.request(method, f"/{path}?nonce={nonce}")
        response = connection.getresponse()
        body = response.read(128)
        if response.status != 200:
            raise RuntimeError(f"{path} returned HTTP {response.status}")
        return body
    finally:
        connection.close()


def verify(address, timeout):
    nonce = secrets.token_hex(16)
    deadline = time.monotonic() + timeout
    while True:
        try:
            reply = request(address, "GET", "proof", nonce)
            break
        except (OSError, http.client.HTTPException):
            if time.monotonic() >= deadline:
                raise
            time.sleep(1)
    if reply != f"{nonce}:30".encode("ascii"):
        raise RuntimeError(f"Wrong challenge or computation result {reply!r}")
    if request(address, "POST", "received", nonce) != b"ok":
        raise RuntimeError("Server did not acknowledge the receipt")
    print(f"Verified shelf GET and POST on {address} with sum 30")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("address", type=ipaddress.IPv4Address)
    parser.add_argument("--timeout", type=float, default=90)
    args = parser.parse_args()
    verify(str(args.address), args.timeout)

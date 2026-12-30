"""Exercise the actual Keid sstpc on loopback. Stop before PPP or authentication."""

import os
from pathlib import Path
import socket
import ssl
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SSTPC = Path(os.environ.get("SSTPC", ROOT / "build/sstpc/sstpc")).resolve()
TIMEOUT = 5


class LocalTLS(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        directory = tempfile.TemporaryDirectory()
        cls.addClassCleanup(directory.cleanup)
        tmp = Path(directory.name)
        cls.cert, key, config = tmp / "cert.pem", tmp / "key.pem", tmp / "openssl.cnf"
        config.write_text("""[req]
distinguished_name = names
prompt = no
x509_extensions = extensions
[names]
CN = vpn.example.test
[extensions]
subjectAltName = DNS:vpn.example.test,IP:127.0.0.1
basicConstraints = critical,CA:TRUE
""")
        # Trust this identity only in the child process. No system trust changes.
        subprocess.run([
            "/usr/bin/openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes",
            "-x509", "-days", "1", "-config", config, "-keyout", key, "-out", cls.cert,
        ], check=True, stderr=subprocess.PIPE, timeout=15)
        cls.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        cls.context.load_cert_chain(cls.cert, key)

    def handshake(self, host=None, *, trusted=True):
        with socket.socket() as server, tempfile.TemporaryFile() as output:
            server.settimeout(TIMEOUT)
            server.bind(("127.0.0.1", 0))
            server.listen(1)
            command = [
                SSTPC, "--log-stderr", "--log-level", "4", "--tls-ext",
                "--ca-cert", self.cert if trusted else "/etc/ssl/cert.pem",
                "--user", "fixture", "--password", "-",
            ]
            if host:
                # Set a DNS identity without resolving any external host.
                command.extend(["--host", host])
            command.extend([f"127.0.0.1:{server.getsockname()[1]}", "--", "noauth"])
            with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=output,
                                  stderr=subprocess.STDOUT) as client:
                try:
                    client.stdin.write(b"fixture\n")
                    client.stdin.close()
                    conn, _ = server.accept()
                    with conn:
                        conn.settimeout(TIMEOUT)
                        with self.context.wrap_socket(conn, server_side=True) as tls:
                            request = b""
                            while b"\r\n\r\n" not in request:
                                chunk = tls.recv(1024)
                                self.assertTrue(chunk, "Missing SSTP HTTP handshake")
                                request += chunk
                            self.assertTrue(request.startswith(b"SSTP_DUPLEX_POST "))
                            tls.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 18446744073709551615\r\n\r\n")
                            # sstpc checks trust and identity before its first SSTP packet.
                            first = tls.recv(64)
                    client.wait(timeout=TIMEOUT)
                finally:
                    if client.poll() is None:
                        client.kill()
                        client.wait()
                output.seek(0)
                return first, output.read().decode(errors="replace")

    def test_trusted_dns_name(self):
        first, log = self.handshake("vpn.example.test")
        self.assertTrue(first, log)

    def test_trusted_ip_with_port(self):
        first, log = self.handshake()
        self.assertTrue(first, log)

    def test_wrong_name_even_when_trusted(self):
        first, log = self.handshake("wrong.example.test")
        self.assertFalse(first, log)
        self.assertIn("Verification of server certificate failed", log)

    def test_untrusted_certificate_even_when_name_matches(self):
        first, log = self.handshake("vpn.example.test", trusted=False)
        self.assertFalse(first, log)
        self.assertIn("Verification of server certificate failed", log)

    def test_password_dash_reads_stdin(self):
        result = subprocess.run(
            [SSTPC, "--user", "fixture", "--password", "-", "127.0.0.1:1", "--", "noauth"],
            input=b"\n", capture_output=True, timeout=TIMEOUT,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"The password from standard input is empty", result.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)

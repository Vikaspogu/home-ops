import gzip
import http.client
import importlib.util
import json
import pathlib
import socket
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MODULE_PATH = pathlib.Path(__file__).with_name("stream-retry-proxy.py")
SPEC = importlib.util.spec_from_file_location("stream_retry_proxy", MODULE_PATH)
assert SPEC is not None and SPEC.loader is not None
proxy = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(proxy)


def _stream_payload(fexp: str) -> bytes:
    url = f"https://pproxy.example/videoplayback?id=abc&fexp={fexp}&itag=18"
    return json.dumps({"title": "test", "videoStreams": [{"url": url}], "audioStreams": []}).encode()


class UnitTests(unittest.TestCase):
    def test_has_blocked_experiment(self) -> None:
        blocked = frozenset({"52227522"})
        self.assertTrue(proxy.has_blocked_experiment(_stream_payload("111,52227522,222"), blocked))
        self.assertTrue(proxy.has_blocked_experiment(_stream_payload("111%2C52227522%2C222"), blocked))
        self.assertFalse(proxy.has_blocked_experiment(_stream_payload("111,222"), blocked))
        self.assertFalse(proxy.has_blocked_experiment(b"not-json", blocked))
        gz = gzip.compress(_stream_payload("52227522"))
        self.assertTrue(proxy.has_blocked_experiment(gz, blocked, content_encoding="gzip"))

    def test_filter_headers_strips_connection_named_headers(self) -> None:
        headers = [("Connection", "keep-alive, X-Custom-Hop"), ("X-Custom-Hop", "1"), ("Origin", "https://yt.example")]
        self.assertEqual(proxy.filter_headers(headers), [("Origin", "https://yt.example")])


class IntegrationTests(unittest.TestCase):
    def _start_stack(
        self,
        responses: list[tuple[int, bytes, dict[str, str]]],
        *,
        max_attempts: int = 4,
        max_response_bytes: int = proxy.MAX_RESPONSE_BYTES,
    ):
        state = {"calls": 0, "headers": []}

        class Upstream(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format: str, *args) -> None:
                return

            def do_GET(self) -> None:
                idx = min(state["calls"], len(responses) - 1)
                state["calls"] += 1
                state["headers"].append(dict(self.headers.items()))
                status, body, extra = responses[idx]
                self.send_response(status)
                for k, v in extra.items():
                    self.send_header(k, v)
                if status not in (204, 304):
                    self.send_header("Content-Length", str(len(body)))
                self.send_header("Connection", "close")
                self.end_headers()
                if status not in (204, 304) and body:
                    self.wfile.write(body)

        upstream = ThreadingHTTPServer(("127.0.0.1", 0), Upstream)
        proxy_srv = proxy.ProxyServer(
            ("127.0.0.1", 0),
            upstream_host="127.0.0.1",
            upstream_port=upstream.server_port,
            blocked_fexps=frozenset({"52227522"}),
            max_attempts=max_attempts,
            max_response_bytes=max_response_bytes,
        )
        t_up = threading.Thread(target=upstream.serve_forever, daemon=True)
        t_px = threading.Thread(target=proxy_srv.serve_forever, daemon=True)
        t_up.start()
        t_px.start()

        def cleanup() -> None:
            proxy_srv.shutdown()
            proxy_srv.server_close()
            upstream.shutdown()
            upstream.server_close()
            t_px.join(timeout=2)
            t_up.join(timeout=2)

        self.addCleanup(cleanup)
        return proxy_srv.server_port, state

    def _get(self, port: int, path: str, headers: dict[str, str] | None = None):
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
        try:
            conn.request("GET", path, headers=headers or {})
            resp = conn.getresponse()
            return resp.status, dict(resp.getheaders()), resp.read()
        finally:
            conn.close()

    def test_retries_until_clean_and_preserves_cors(self) -> None:
        port, state = self._start_stack(
            [
                (200, _stream_payload("111,52227522"), {"Content-Type": "application/json"}),
                (200, _stream_payload("111,999"), {"Content-Type": "application/json", "Access-Control-Allow-Origin": "*"}),
            ]
        )
        status, headers, body = self._get(port, "/streams/abc123", {"Accept-Encoding": "gzip", "Origin": "https://yt.example"})
        self.assertEqual(status, 200)
        self.assertEqual(state["calls"], 2)
        self.assertEqual(headers.get("X-Piped-Retry-Attempts"), "2")
        self.assertEqual(headers.get("Access-Control-Allow-Origin"), "*")
        self.assertNotIn("Accept-Encoding", state["headers"][0])
        self.assertNotIn(b"52227522", body)

    def test_exhausts_attempts_and_returns_last_response(self) -> None:
        port, state = self._start_stack([(200, _stream_payload("52227522"), {})], max_attempts=3)
        status, headers, body = self._get(port, "/streams/abc123")
        self.assertEqual(status, 200)
        self.assertEqual(state["calls"], 3)
        self.assertEqual(headers.get("X-Piped-Retry-Attempts"), "3")
        self.assertIn(b"52227522", body)

    def test_does_not_retry_non_200_or_non_stream_path(self) -> None:
        port, state = self._start_stack([(500, b'{"error":"boom"}', {})])
        status, headers, _ = self._get(port, "/streams/abc123")
        self.assertEqual(status, 500)
        self.assertEqual(state["calls"], 1)
        self.assertEqual(headers.get("X-Piped-Retry-Attempts"), "1")

        port2, state2 = self._start_stack([(200, _stream_payload("52227522"), {})])
        status2, headers2, _ = self._get(port2, "/streams/nested/path")
        self.assertEqual(status2, 200)
        self.assertEqual(state2["calls"], 1)
        self.assertIsNone(headers2.get("X-Piped-Retry-Attempts"))

    def test_returns_502_when_upstream_down(self) -> None:
        sock = socket.socket()
        sock.bind(("127.0.0.1", 0))
        unused_port = sock.getsockname()[1]
        sock.close()
        proxy_srv = proxy.ProxyServer(("127.0.0.1", 0), upstream_port=unused_port, max_attempts=2)
        t = threading.Thread(target=proxy_srv.serve_forever, daemon=True)
        t.start()
        self.addCleanup(lambda: (proxy_srv.shutdown(), proxy_srv.server_close(), t.join(timeout=2)))
        status, _, body = self._get(proxy_srv.server_port, "/streams/abc123")
        self.assertEqual(status, 502)
        self.assertIn(b"upstream unavailable", body)

    def test_oversized_response_streams_through_with_headers(self) -> None:
        payload = b"x" * 2048
        port, _ = self._start_stack([(200, payload, {"Access-Control-Allow-Origin": "*"})], max_response_bytes=512)
        status, headers, body = self._get(port, "/streams/abc123")
        self.assertEqual(status, 200)
        self.assertEqual(headers.get("Access-Control-Allow-Origin"), "*")
        self.assertEqual(body, payload)

    def test_truncated_oversized_response_fails_client_framing(self) -> None:
        listener = socket.socket()
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        up_port = listener.getsockname()[1]

        def serve_truncated() -> None:
            try:
                conn, _ = listener.accept()
                with conn:
                    conn.recv(4096)
                    conn.sendall(
                        b"HTTP/1.1 200 OK\r\nContent-Length: 00000004096\r\nConnection: close\r\n\r\n" + b"a" * 1024
                    )
            finally:
                listener.close()

        t_up = threading.Thread(target=serve_truncated, daemon=True)
        t_up.start()
        proxy_srv = proxy.ProxyServer(("127.0.0.1", 0), upstream_port=up_port, max_response_bytes=512)
        t_px = threading.Thread(target=proxy_srv.serve_forever, daemon=True)
        t_px.start()
        self.addCleanup(lambda: (proxy_srv.shutdown(), proxy_srv.server_close(), t_px.join(timeout=2), t_up.join(timeout=2)))
        with self.assertRaises(http.client.IncompleteRead):
            self._get(proxy_srv.server_port, "/streams/abc123")

    def test_oversized_http10_client_receives_raw_body(self) -> None:
        payload = b"y" * 2048
        port, _ = self._start_stack(
            [(200, payload, {"Content-Type": "application/json"})],
            max_response_bytes=512,
        )
        with socket.create_connection(("127.0.0.1", port), timeout=5) as sock:
            sock.sendall(b"GET /streams/abc123 HTTP/1.0\r\nHost: localhost\r\n\r\n")
            chunks = []
            while data := sock.recv(4096):
                chunks.append(data)
        raw = b"".join(chunks)
        head, _, body = raw.partition(b"\r\n\r\n")
        self.assertNotIn(b"transfer-encoding", head.lower())
        self.assertIn(b"content-length: 2048", head.lower())
        self.assertEqual(body, payload)


if __name__ == "__main__":
    unittest.main()

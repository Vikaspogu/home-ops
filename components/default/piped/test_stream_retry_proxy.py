import gzip
import http.client
import importlib.util
import json
import pathlib
import socket
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MODULE_PATH = pathlib.Path(__file__).with_name("stream-retry-proxy.py")
SPEC = importlib.util.spec_from_file_location("stream_retry_proxy", MODULE_PATH)
assert SPEC and SPEC.loader
proxy = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(proxy)


def make_stream_payload(fexp: str, *, in_audio_only: bool = False, title: str = "test") -> bytes:
    url = f"https://pproxy.a113.casa/videoplayback?itag=248&fexp={fexp}&host=rr1.googlevideo.com"
    if in_audio_only:
        data = {
            "title": title,
            "videoStreams": [{"url": "https://pproxy.a113.casa/videoplayback?itag=248&fexp=51565115"}],
            "audioStreams": [{"url": url}],
        }
    else:
        data = {
            "title": title,
            "videoStreams": [{"url": url}],
            "audioStreams": [{"url": "https://pproxy.a113.casa/videoplayback?itag=251&fexp=51565115"}],
        }
    return json.dumps(data).encode("utf-8")


class UnitTests(unittest.TestCase):
    def test_no_dollar_signs_for_envsubst_safety(self) -> None:
        source = MODULE_PATH.read_text(encoding="utf-8")
        self.assertNotIn("$", source)

    def test_server_drains_threads_on_shutdown(self) -> None:
        self.assertFalse(proxy.ProxyServer.daemon_threads)
        self.assertTrue(proxy.ProxyServer.block_on_close)

    def test_is_stream_request(self) -> None:
        self.assertTrue(proxy.is_stream_request("GET", "/streams/5_zmcCsy4EU"))
        self.assertTrue(proxy.is_stream_request("GET", "/streams/5_zmcCsy4EU?foo=bar"))
        self.assertFalse(proxy.is_stream_request("OPTIONS", "/streams/5_zmcCsy4EU"))
        self.assertFalse(proxy.is_stream_request("HEAD", "/streams/5_zmcCsy4EU"))
        self.assertFalse(proxy.is_stream_request("POST", "/streams/5_zmcCsy4EU"))
        self.assertFalse(proxy.is_stream_request("GET", "/streams/"))
        self.assertFalse(proxy.is_stream_request("GET", "/streams/a/b"))
        self.assertFalse(proxy.is_stream_request("GET", "/feed/unauthenticated"))

    def test_has_blocked_experiment(self) -> None:
        blocked = frozenset({"52227522"})
        self.assertTrue(proxy.has_blocked_experiment(make_stream_payload("51565115%2C52227522"), blocked))
        self.assertTrue(proxy.has_blocked_experiment(make_stream_payload("52227522,52338434"), blocked))
        self.assertTrue(
            proxy.has_blocked_experiment(make_stream_payload("51565115%2C52227522", in_audio_only=True), blocked)
        )
        self.assertFalse(proxy.has_blocked_experiment(make_stream_payload("51565115%2C52227521"), blocked))
        self.assertFalse(
            proxy.has_blocked_experiment(
                make_stream_payload("51565115", title="Video mentioning 52227522 in title"),
                blocked,
            )
        )
        hls_only = json.dumps(
            {
                "hls": "https://pproxy.a113.casa/api/manifest/hls_variant/fexp/52227522/file/index.m3u8",
                "videoStreams": [],
                "audioStreams": [],
            }
        ).encode("utf-8")
        self.assertFalse(proxy.has_blocked_experiment(hls_only, blocked))

        gzipped_bad = gzip.compress(make_stream_payload("51565115%2C52227522"))
        self.assertTrue(proxy.has_blocked_experiment(gzipped_bad, blocked, content_encoding="gzip"))
        self.assertFalse(proxy.has_blocked_experiment(gzipped_bad[:-4], blocked, content_encoding="gzip"))
        self.assertFalse(proxy.has_blocked_experiment(b"not-json", blocked))

    def test_header_filtering_respects_connection_tokens(self) -> None:
        headers = [
            ("Connection", "keep-alive, X-Custom-Hop"),
            ("X-Custom-Hop", "drop-me"),
            ("Accept-Encoding", "gzip, br"),
            ("Authorization", "Bearer tok"),
        ]
        filtered = proxy.filter_request_headers(headers, strip_accept_encoding=True)
        self.assertEqual(filtered, [("Authorization", "Bearer tok")])

    def test_extract_content_length(self) -> None:
        self.assertEqual(proxy.extract_content_length([("Content-Length", "42")]), 42)
        self.assertIsNone(proxy.extract_content_length([("Content-Length", "42"), ("Content-Length", "99")]))
        self.assertIsNone(proxy.extract_content_length([("Content-Length", "-1")]))
        self.assertIsNone(proxy.extract_content_length([("Content-Length", "+5")]))
        self.assertIsNone(proxy.extract_content_length([("Content-Length", "1_0")]))
        self.assertIsNone(proxy.extract_content_length([("Content-Length", "abc")]))


class IntegrationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.stream_responses: list[tuple[int, bytes] | str] = []
        self.seen_requests: list[tuple[str, str, dict[str, str], bytes]] = []
        self.slow_headers_sent = threading.Event()
        self.slow_release = threading.Event()
        outer = self

        class MockUpstreamHandler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format: str, *args) -> None:
                return

            def _read_body(self) -> bytes:
                te = self.headers.get("Transfer-Encoding", "")
                if "chunked" in te.lower():
                    chunks = []
                    while True:
                        line = self.rfile.readline()
                        size = int(line.split(b";", 1)[0].strip(), 16)
                        if size == 0:
                            self.rfile.readline()
                            break
                        chunks.append(self.rfile.read(size))
                        self.rfile.read(2)
                    return b"".join(chunks)
                cl = int(self.headers.get("Content-Length", "0"))
                return self.rfile.read(cl) if cl > 0 else b""

            def _record(self) -> bytes:
                body = self._read_body()
                outer.seen_requests.append(
                    (
                        self.command,
                        self.path,
                        {k.lower(): v for k, v in self.headers.items()},
                        body,
                    )
                )
                return body

            def do_GET(self) -> None:
                body = self._record()
                if self.path.startswith("/streams/"):
                    if body:
                        self.send_response(200)
                        self.send_header("Content-Type", "application/octet-stream")
                        self.send_header("Content-Length", str(len(body)))
                        self.end_headers()
                        self.wfile.write(body)
                        return
                    item = outer.stream_responses.pop(0)
                    if item == "drop":
                        self.close_connection = True
                        self.connection.close()
                        return
                    if item == "truncated":
                        self.send_response(200)
                        self.send_header("Content-Type", "application/json")
                        self.send_header("Content-Length", "500")
                        self.end_headers()
                        self.wfile.write(b'{"partial":')
                        self.wfile.flush()
                        self.close_connection = True
                        return
                    if item == "not_modified":
                        self.send_response(304)
                        self.send_header("Content-Length", "12345")
                        self.send_header("ETag", '"v1"')
                        self.end_headers()
                        return
                    status, payload = item
                    self.send_response(status)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Access-Control-Allow-Origin", "*")
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
                    return

                if self.path == "/slow-stream":
                    self.send_response(200)
                    self.send_header("Content-Type", "text/plain")
                    self.send_header("Content-Length", "10")
                    self.end_headers()
                    self.wfile.write(b"hello")
                    self.wfile.flush()
                    outer.slow_headers_sent.set()
                    outer.slow_release.wait(timeout=5)
                    self.wfile.write(b"world")
                    self.wfile.flush()
                    return
                if self.path == "/chunked":
                    self.send_response(200)
                    self.send_header("Content-Type", "text/plain")
                    self.send_header("Transfer-Encoding", "chunked")
                    self.end_headers()
                    self.wfile.write(b"5\r\nhello\r\n0\r\n\r\n")
                    return

                if self.path == "/conn-cl":
                    self.send_response(200)
                    self.send_header("Content-Type", "text/plain")
                    self.send_header("Connection", "close, Content-Length")
                    self.send_header("Content-Length", "5")
                    self.end_headers()
                    self.wfile.write(b"hello")
                    self.close_connection = True
                    return

                if self.path == "/truncated":
                    self.send_response(200)
                    self.send_header("Content-Type", "text/plain")
                    self.send_header("Content-Length", "100")
                    self.end_headers()
                    self.wfile.write(b"short")
                    self.wfile.flush()
                    self.close_connection = True
                    return

                if self.path == "/empty":
                    self.send_response(204)
                    self.end_headers()
                    return

                payload = b'{"ok":true}'
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            def do_POST(self) -> None:
                body = self._record()
                self.send_response(201)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_OPTIONS(self) -> None:
                self._record()
                self.send_response(204)
                self.send_header("Access-Control-Allow-Origin", "*")
                self.end_headers()

        self.upstream = ThreadingHTTPServer(("127.0.0.1", 0), MockUpstreamHandler)
        self.upstream_thread = threading.Thread(target=self.upstream.serve_forever, daemon=True)
        self.upstream_thread.start()

        self.proxy_server = proxy.ProxyServer(
            ("127.0.0.1", 0),
            upstream_host="127.0.0.1",
            upstream_port=self.upstream.server_port,
            blocked_fexps=frozenset({"52227522"}),
            max_attempts=4,
            stream_timeout=5.0,
            passthrough_timeout=5.0,
            client_timeout=0.5,
            max_stream_response_bytes=1024,
        )
        self.proxy_thread = threading.Thread(target=self.proxy_server.serve_forever, daemon=True)
        self.proxy_thread.start()

    def tearDown(self) -> None:
        self.proxy_server.shutdown()
        self.proxy_server.server_close()
        self.upstream.shutdown()
        self.upstream.server_close()

    def _request(self, method: str, path: str, body: bytes | None = None, headers: dict[str, str] | None = None):
        conn = http.client.HTTPConnection("127.0.0.1", self.proxy_server.server_port, timeout=5)
        try:
            conn.request(method, path, body=body, headers=headers or {})
            resp = conn.getresponse()
            data = resp.read()
            return resp.status, dict(resp.getheaders()), data
        finally:
            conn.close()

    def test_retries_until_clean_extraction(self) -> None:
        bad = make_stream_payload("51565115%2C52227522", title="bad")
        good = make_stream_payload("51565116%2C52227521", title="good")
        self.stream_responses = [(200, bad), (200, bad), (200, good)]

        status, headers, body = self._request(
            "GET",
            "/streams/5_zmcCsy4EU",
            headers={"Accept-Encoding": "gzip, br"},
        )
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body)["title"], "good")
        self.assertEqual(headers.get("X-Piped-Retry-Attempts"), "3")
        self.assertEqual(headers.get("Access-Control-Allow-Origin"), "*")
        self.assertEqual(len(self.seen_requests), 3)
        for _, _, seen_headers, _ in self.seen_requests:
            self.assertNotIn("accept-encoding", seen_headers)

    def test_exhausts_max_attempts_and_returns_last_200(self) -> None:
        bad = make_stream_payload("51565115%2C52227522", title="still-bad")
        self.stream_responses = [(200, bad)] * 4

        status, headers, body = self._request("GET", "/streams/5_zmcCsy4EU")
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body)["title"], "still-bad")
        self.assertEqual(headers.get("X-Piped-Retry-Attempts"), "4")
        self.assertEqual(len(self.seen_requests), 4)

    def test_does_not_retry_non_200(self) -> None:
        self.stream_responses = [(500, b'{"error":"Sign in to confirm"}')]

        status, headers, body = self._request("GET", "/streams/badvideo")
        self.assertEqual(status, 500)
        self.assertEqual(headers.get("X-Piped-Retry-Attempts"), "1")
        self.assertEqual(len(self.seen_requests), 1)
        self.assertIn(b"Sign in", body)

    def test_oversized_stream_response_streams_through_without_retry(self) -> None:
        large_payload = make_stream_payload("51565115%2C52227522", title="x" * 2048)
        self.stream_responses = [(200, large_payload)]

        status, headers, body = self._request("GET", "/streams/largevideo")
        self.assertEqual(status, 200)
        self.assertEqual(body, large_payload)
        self.assertEqual(headers.get("X-Piped-Retry-Attempts"), "1")
        self.assertEqual(len(self.seen_requests), 1)

    def test_falls_back_to_prior_200_if_retry_drops_connection(self) -> None:
        bad = make_stream_payload("51565115%2C52227522", title="fallback")
        self.stream_responses = [(200, bad), "drop"]

        status, headers, body = self._request("GET", "/streams/5_zmcCsy4EU")
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body)["title"], "fallback")
        self.assertEqual(headers.get("X-Piped-Retry-Attempts"), "1")

    def test_truncated_stream_response_falls_back_or_502(self) -> None:
        self.stream_responses = ["truncated"]
        status, _, _ = self._request("GET", "/streams/5_zmcCsy4EU")
        self.assertEqual(status, 502)

        bad = make_stream_payload("51565115%2C52227522", title="fallback-trunc")
        self.stream_responses = [(200, bad), "truncated"]
        status, headers, body = self._request("GET", "/streams/5_zmcCsy4EU")
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body)["title"], "fallback-trunc")
        self.assertEqual(headers.get("X-Piped-Retry-Attempts"), "1")

    def test_stream_get_with_zero_content_length_still_retries(self) -> None:
        bad = make_stream_payload("51565115%2C52227522", title="bad")
        good = make_stream_payload("51565116%2C52227521", title="good-cl0")
        self.stream_responses = [(200, bad), (200, good)]

        status, headers, body = self._request(
            "GET",
            "/streams/5_zmcCsy4EU",
            headers={"Content-Length": "0"},
        )
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body)["title"], "good-cl0")
        self.assertEqual(headers.get("X-Piped-Retry-Attempts"), "2")

    def test_passthrough_rejects_non_digit_content_length(self) -> None:
        for bad_cl in ("+5", "1_0"):
            with self.subTest(content_length=bad_cl):
                status, _, _ = self._request("POST", "/login", headers={"Content-Length": bad_cl})
                self.assertEqual(status, 400)

    def test_stream_304_with_content_length_is_not_treated_as_truncated(self) -> None:
        self.stream_responses = ["not_modified"]
        status, headers, body = self._request("GET", "/streams/5_zmcCsy4EU")
        self.assertEqual(status, 304)
        self.assertEqual(body, b"")
        self.assertEqual(headers.get("ETag"), '"v1"')
        self.assertEqual(headers.get("X-Piped-Retry-Attempts"), "1")

    def test_shutdown_flag_during_response_closes_keepalive_immediately(self) -> None:
        proxy_server = proxy.ProxyServer(
            ("127.0.0.1", 0),
            upstream_host="127.0.0.1",
            upstream_port=self.upstream.server_port,
            blocked_fexps=frozenset({"52227522"}),
            max_attempts=4,
            stream_timeout=5.0,
            passthrough_timeout=5.0,
            client_timeout=5.0,
        )
        proxy_thread = threading.Thread(target=proxy_server.serve_forever, daemon=True)
        proxy_thread.start()
        conn = http.client.HTTPConnection("127.0.0.1", proxy_server.server_port, timeout=5)
        try:
            conn.request("GET", "/slow-stream", headers={"Connection": "keep-alive"})
            self.assertTrue(self.slow_headers_sent.wait(timeout=5))
            resp = conn.getresponse()
            first = resp.read(5)
            self.assertEqual(first, b"hello")
            # Signal shutdown after headers have already been sent without Connection: close.
            proxy_server.shutting_down.set()
            self.slow_release.set()
            rest = resp.read()
            self.assertEqual(rest, b"world")

            # Keep client socket open; handler must still exit without waiting for client_timeout.
            start = time.monotonic()
            proxy_server.shutdown()
            proxy_server.server_close()
            elapsed = time.monotonic() - start
            self.assertLess(elapsed, 2.0)
        finally:
            self.slow_release.set()
            conn.close()
            proxy_thread.join(timeout=2)

    def test_stream_get_with_body_falls_through_to_passthrough(self) -> None:
        conn = http.client.HTTPConnection("127.0.0.1", self.proxy_server.server_port, timeout=5)
        try:
            conn.request("GET", "/streams/5_zmcCsy4EU", body=b"hello")
            resp1 = conn.getresponse()
            self.assertEqual(resp1.status, 200)
            self.assertEqual(resp1.read(), b"hello")

            # Keep-alive connection stays cleanly synchronized for subsequent requests.
            conn.request("GET", "/feed")
            resp2 = conn.getresponse()
            self.assertEqual(resp2.status, 200)
            self.assertEqual(resp2.read(), b'{"ok":true}')
        finally:
            conn.close()

    def test_passthrough_preserves_methods_chunked_and_headers(self) -> None:
        status, _, body = self._request(
            "POST",
            "/login",
            body=b'{"user":"a"}',
            headers={"Accept-Encoding": "gzip"},
        )
        self.assertEqual(status, 201)
        self.assertEqual(body, b'{"user":"a"}')
        self.assertEqual(self.seen_requests[0][2].get("accept-encoding"), "gzip")

        # Chunked POST request streams cleanly without buffering.
        with socket.create_connection(("127.0.0.1", self.proxy_server.server_port), timeout=5) as sock:
            sock.sendall(
                b"POST /upload HTTP/1.1\r\n"
                b"Host: localhost\r\n"
                b"Transfer-Encoding: chunked\r\n"
                b"Connection: close\r\n\r\n"
                b"5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"
            )
            raw_resp = b""
            while True:
                chunk = sock.recv(4096)
                if not chunk:
                    break
                raw_resp += chunk
        self.assertIn(b"HTTP/1.1 201 Created", raw_resp)
        self.assertTrue(raw_resp.endswith(b"hello world"))

        status, headers, body = self._request("OPTIONS", "/streams/5_zmcCsy4EU")
        self.assertEqual(status, 204)
        self.assertEqual(headers.get("Access-Control-Allow-Origin"), "*")
        self.assertEqual(body, b"")

        status, headers, body = self._request("GET", "/chunked")
        self.assertEqual(status, 200)
        self.assertEqual(body, b"hello")
        self.assertEqual(headers.get("Connection"), "close")

        status, headers, body = self._request("GET", "/conn-cl")
        self.assertEqual(status, 200)
        self.assertEqual(body, b"hello")
        self.assertEqual(headers.get("Connection"), "close")

        status, _, body = self._request("GET", "/empty")
        self.assertEqual(status, 204)
        self.assertEqual(body, b"")

    def test_truncated_upstream_response_closes_client_connection(self) -> None:
        conn = http.client.HTTPConnection("127.0.0.1", self.proxy_server.server_port, timeout=5)
        try:
            conn.request("GET", "/truncated")
            resp = conn.getresponse()
            with self.assertRaises(http.client.IncompleteRead) as ctx:
                resp.read()
            self.assertEqual(ctx.exception.partial, b"short")
        finally:
            conn.close()

    def test_idle_client_connection_times_out(self) -> None:
        with socket.create_connection(("127.0.0.1", self.proxy_server.server_port), timeout=3) as sock:
            sock.settimeout(3.0)
            data = sock.recv(1024)
            self.assertEqual(data, b"")


if __name__ == "__main__":
    unittest.main()

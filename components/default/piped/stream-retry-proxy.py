# ponytail: works around TeamNewPipe/NewPipe#13824 (YouTube fexp=52227522 403s on VISIONOS). Remove once NewPipeExtractor/piped-backend fixes VISIONOS playback.
import gzip
import http.client
import json
import os
import re
import signal
import sys
import threading
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

STREAM_PATH_RE = re.compile(r"/streams/[^/]+")
HOP_BY_HOP = frozenset(
    {
        "connection",
        "keep-alive",
        "proxy-authenticate",
        "proxy-authorization",
        "te",
        "trailers",
        "transfer-encoding",
        "upgrade",
    }
)
MAX_RESPONSE_BYTES = 2 * 1024 * 1024


def parse_blocked_fexps(raw: str) -> frozenset[str]:
    return frozenset(item.strip() for item in raw.split(",") if item.strip())


def has_blocked_experiment(
    body: bytes,
    blocked_fexps: frozenset[str],
    content_encoding: str = "",
) -> bool:
    if not blocked_fexps or not body:
        return False
    payload = body
    if "gzip" in content_encoding.lower():
        try:
            payload = gzip.decompress(body)
        except (OSError, EOFError, zlib.error):
            return False
    try:
        data = json.loads(payload)
    except (UnicodeDecodeError, json.JSONDecodeError):
        return False
    if not isinstance(data, dict):
        return False
    for key in ("videoStreams", "audioStreams"):
        streams = data.get(key)
        if not isinstance(streams, list):
            continue
        for stream in streams:
            url = stream.get("url") if isinstance(stream, dict) else None
            if not isinstance(url, str):
                continue
            for raw_fexp in parse_qs(urlsplit(url).query).get("fexp", ()):
                if any(exp.strip() in blocked_fexps for exp in raw_fexp.split(",")):
                    return True
    return False


def filter_headers(
    headers: list[tuple[str, str]],
    extra_skip: frozenset[str] = frozenset(),
) -> list[tuple[str, str]]:
    skip = set(HOP_BY_HOP) | set(extra_skip)
    for k, v in headers:
        if k.lower() == "connection":
            skip.update(t.strip().lower() for t in v.split(",") if t.strip())
    return [(k, v) for k, v in headers if k.lower() not in skip]


class ProxyServer(ThreadingHTTPServer):
    daemon_threads = False
    block_on_close = True
    allow_reuse_address = True

    def __init__(
        self,
        server_address: tuple[str, int],
        upstream_host: str = "127.0.0.1",
        upstream_port: int = 8080,
        blocked_fexps: frozenset[str] = frozenset({"52227522"}),
        max_attempts: int = 4,
        stream_timeout: float = 20.0,
        client_timeout: float = 30.0,
        max_response_bytes: int = MAX_RESPONSE_BYTES,
        max_concurrent: int = 8,
    ):
        self.upstream_host = upstream_host
        self.upstream_port = upstream_port
        self.blocked_fexps = blocked_fexps
        self.max_attempts = max(1, max_attempts)
        self.stream_timeout = stream_timeout
        self.client_timeout = client_timeout
        self.max_response_bytes = max(1, max_response_bytes)
        self.semaphore = threading.Semaphore(max(1, max_concurrent))
        super().__init__(server_address, RetryProxyHandler)


class RetryProxyHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def setup(self) -> None:
        self.timeout = self.server.client_timeout
        super().setup()

    def log_message(self, format: str, *args) -> None:
        return

    def _log(self, msg: str) -> None:
        print(f"retry-proxy: {msg}", file=sys.stderr, flush=True)

    def _fetch_upstream(
        self, req_headers: list[tuple[str, str]]
    ) -> tuple[int, str, list[tuple[str, str]], bytes, tuple[http.client.HTTPConnection, http.client.HTTPResponse] | None]:
        conn = http.client.HTTPConnection(
            self.server.upstream_host,
            self.server.upstream_port,
            timeout=self.server.stream_timeout,
        )
        keep_open = False
        try:
            conn.putrequest("GET", self.path, skip_host=True, skip_accept_encoding=True)
            has_host = False
            for k, v in req_headers:
                if k.lower() == "host":
                    has_host = True
                conn.putheader(k, v)
            if not has_host:
                conn.putheader("Host", f"{self.server.upstream_host}:{self.server.upstream_port}")
            conn.putheader("Connection", "close")
            conn.endheaders()

            resp = conn.getresponse()
            headers = list(resp.getheaders())
            no_body = resp.status in (204, 304) or 100 <= resp.status < 200
            if no_body:
                return resp.status, resp.reason, headers, b"", None

            body = resp.read(self.server.max_response_bytes + 1)
            if len(body) > self.server.max_response_bytes:
                keep_open = True
                return resp.status, resp.reason, headers, body, (conn, resp)

            is_chunked = any(k.lower() == "transfer-encoding" for k, _ in headers)
            cl_values = {v.strip() for k, v in headers if k.lower() == "content-length"}
            if not is_chunked and len(cl_values) == 1:
                raw_cl = next(iter(cl_values))
                if raw_cl.isascii() and raw_cl.isdigit() and len(raw_cl) <= 10 and len(body) < int(raw_cl):
                    raise http.client.IncompleteRead(body, int(raw_cl) - len(body))

            return resp.status, resp.reason, headers, body, None
        finally:
            if not keep_open:
                conn.close()

    def _send_headers(
        self,
        status: int,
        reason: str,
        headers: list[tuple[str, str]],
        content_length: int | None,
        attempts: int | None = None,
        chunked: bool = False,
    ) -> bool:
        self.close_connection = True
        self.send_response_only(status, reason)
        has_date = False
        for k, v in filter_headers(headers, extra_skip=frozenset({"content-length"})):
            if k.lower() == "date":
                has_date = True
            self.send_header(k, v)
        if not has_date:
            self.send_header("Date", self.date_time_string())
        if attempts is not None:
            self.send_header("X-Piped-Retry-Attempts", str(attempts))
        no_body = status in (204, 304) or 100 <= status < 200
        if not no_body:
            if chunked:
                self.send_header("Transfer-Encoding", "chunked")
            elif content_length is not None:
                self.send_header("Content-Length", str(content_length))
        self.send_header("Connection", "close")
        self.end_headers()
        return no_body

    def _send(
        self,
        status: int,
        reason: str,
        headers: list[tuple[str, str]],
        body: bytes,
        attempts: int | None = None,
    ) -> None:
        no_body = self._send_headers(status, reason, headers, len(body), attempts=attempts)
        if not no_body and body:
            self.wfile.write(body)

    def _write_chunk(self, data: bytes) -> None:
        if data:
            self.wfile.write(f"{len(data):x}\r\n".encode("ascii") + data + b"\r\n")

    def do_GET(self) -> None:
        req_headers = filter_headers(
            list(self.headers.items()),
            extra_skip=frozenset({"accept-encoding", "content-length"}),
        )
        is_stream = STREAM_PATH_RE.fullmatch(urlsplit(self.path).path) is not None
        max_attempts = self.server.max_attempts if is_stream else 1
        last_result: tuple[int, str, list[tuple[str, str]], bytes, int] | None = None

        # ponytail: single semaphore bounds concurrent buffered responses under the 128Mi sidecar limit.
        with self.server.semaphore:
            for attempt in range(1, max_attempts + 1):
                try:
                    status, reason, resp_headers, body, stream_tail = self._fetch_upstream(req_headers)
                except (OSError, http.client.HTTPException) as exc:
                    self._log(f"{self.path} upstream error on attempt {attempt}/{max_attempts}: {exc}")
                    break

                if stream_tail is not None:
                    conn, resp = stream_tail
                    self._log(f"{self.path} response exceeded {self.server.max_response_bytes} bytes, streaming through")
                    is_chunked = any(k.lower() == "transfer-encoding" for k, _ in resp_headers)
                    cl_values = {v.strip() for k, v in resp_headers if k.lower() == "content-length"}
                    expected_len: int | None = None
                    if not is_chunked and len(cl_values) == 1:
                        raw_cl = next(iter(cl_values))
                        if raw_cl.isascii() and raw_cl.isdigit():
                            try:
                                expected_len = int(raw_cl)
                            except ValueError:
                                expected_len = None
                    use_chunked = self.request_version != "HTTP/1.0"
                    try:
                        no_body = self._send_headers(
                            status,
                            reason,
                            resp_headers,
                            None if use_chunked else expected_len,
                            attempts=attempt if is_stream else None,
                            chunked=use_chunked,
                        )
                        if not no_body:
                            if use_chunked:
                                self._write_chunk(body)
                            elif body:
                                self.wfile.write(body)
                            sent = len(body)
                            while chunk := resp.read1(65536):
                                if use_chunked:
                                    self._write_chunk(chunk)
                                else:
                                    self.wfile.write(chunk)
                                sent += len(chunk)
                            if expected_len is not None and sent != expected_len:
                                self._log(f"{self.path} truncated upstream stream ({sent}/{expected_len} bytes)")
                            elif use_chunked:
                                self.wfile.write(b"0\r\n\r\n")
                    except (OSError, http.client.HTTPException) as exc:
                        self._log(f"{self.path} stream error: {exc}")
                    finally:
                        conn.close()
                    return

                last_result = (status, reason, resp_headers, body, attempt)
                encoding = next((v for k, v in resp_headers if k.lower() == "content-encoding"), "")
                if (
                    not is_stream
                    or status != 200
                    or not has_blocked_experiment(body, self.server.blocked_fexps, encoding)
                ):
                    if attempt > 1:
                        self._log(f"{self.path} succeeded on attempt {attempt}/{max_attempts}")
                    break

                if attempt < max_attempts:
                    self._log(f"{self.path} hit blocked fexp on attempt {attempt}/{max_attempts}, retrying")
                else:
                    self._log(f"{self.path} exhausted {attempt} attempts with blocked fexp, returning last response")

            if last_result is not None:
                status, reason, resp_headers, body, attempts_used = last_result
                self._send(status, reason, resp_headers, body, attempts=attempts_used if is_stream else None)
                return

        self._send(502, "Bad Gateway", [("Content-Type", "application/json")], b'{"error":"upstream unavailable"}')


def main() -> None:
    listen_port = int(os.environ.get("LISTEN_PORT", "8081"))
    upstream_port = int(os.environ.get("UPSTREAM_PORT", "8080"))
    blocked_fexps = parse_blocked_fexps(os.environ.get("BLOCKED_FEXPS", "52227522"))
    max_attempts = int(os.environ.get("MAX_ATTEMPTS", "4"))

    server = ProxyServer(
        ("0.0.0.0", listen_port),
        upstream_port=upstream_port,
        blocked_fexps=blocked_fexps,
        max_attempts=max_attempts,
    )

    def handle_signal(signum, _frame):
        print(f"retry-proxy: received signal {signum}, shutting down", file=sys.stderr, flush=True)
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)

    print(
        f"retry-proxy: listening on 0.0.0.0:{listen_port} -> 127.0.0.1:{upstream_port} "
        f"(blocked_fexps={sorted(blocked_fexps)}, max_attempts={max_attempts})",
        file=sys.stderr,
        flush=True,
    )
    try:
        server.serve_forever()
    finally:
        server.server_close()


if __name__ == "__main__":
    main()

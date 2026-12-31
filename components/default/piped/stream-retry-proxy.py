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
HOP_BY_HOP_HEADERS = frozenset(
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
MAX_STREAM_RESPONSE_BYTES = 2 * 1024 * 1024
STREAM_CHUNK_BYTES = 64 * 1024


def parse_blocked_fexps(raw: str) -> frozenset[str]:
    return frozenset(item.strip() for item in raw.split(",") if item.strip())


def is_stream_request(method: str, raw_path: str) -> bool:
    if method.upper() != "GET":
        return False
    return STREAM_PATH_RE.fullmatch(urlsplit(raw_path).path) is not None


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
            if not isinstance(stream, dict):
                continue
            url = stream.get("url")
            if not isinstance(url, str):
                continue
            for raw_fexp in parse_qs(urlsplit(url).query).get("fexp", ()):
                for exp_id in raw_fexp.split(","):
                    if exp_id.strip() in blocked_fexps:
                        return True
    return False


def _hop_by_hop_names(headers: list[tuple[str, str]]) -> set[str]:
    names = set(HOP_BY_HOP_HEADERS)
    for k, v in headers:
        if k.lower() == "connection":
            for token in v.split(","):
                token = token.strip().lower()
                if token:
                    names.add(token)
    return names


def filter_request_headers(
    headers: list[tuple[str, str]],
    strip_accept_encoding: bool = False,
) -> list[tuple[str, str]]:
    skip = _hop_by_hop_names(headers)
    if strip_accept_encoding:
        skip.add("accept-encoding")
    return [(k, v) for k, v in headers if k.lower() not in skip]


def filter_response_headers(
    headers: list[tuple[str, str]],
    drop_content_length: bool = False,
) -> list[tuple[str, str]]:
    skip = _hop_by_hop_names(headers)
    if drop_content_length:
        skip.add("content-length")
    return [(k, v) for k, v in headers if k.lower() not in skip]


def parse_content_length(raw: str) -> int | None:
    stripped = raw.strip()
    if not stripped or not stripped.isascii() or not stripped.isdigit():
        return None
    return int(stripped)


def extract_content_length(headers: list[tuple[str, str]]) -> int | None:
    values = [v.strip() for k, v in headers if k.lower() == "content-length"]
    if not values:
        return None
    if len(set(values)) != 1:
        return None
    return parse_content_length(values[0])

class ClientBodyError(Exception):
    pass


def stream_fixed_body(rfile, conn: http.client.HTTPConnection, length: int) -> None:
    remaining = length
    while remaining > 0:
        chunk = rfile.read(min(STREAM_CHUNK_BYTES, remaining))
        if not chunk:
            raise ClientBodyError("unexpected EOF reading fixed request body")
        conn.send(chunk)
        remaining -= len(chunk)


def stream_chunked_body(rfile, conn: http.client.HTTPConnection) -> None:
    while True:
        size_line = rfile.readline(65536)
        if not size_line:
            raise ClientBodyError("unexpected EOF reading chunk size")
        size_str = size_line.split(b";", 1)[0].strip()
        try:
            chunk_size = int(size_str, 16)
        except ValueError as exc:
            raise ClientBodyError("invalid chunk size") from exc
        if chunk_size < 0:
            raise ClientBodyError("negative chunk size")
        if chunk_size == 0:
            while True:
                trailer = rfile.readline(65536)
                if not trailer or trailer in (b"\r\n", b"\n"):
                    break
            conn.send(b"0\r\n\r\n")
            return
        remaining = chunk_size
        while remaining > 0:
            piece = rfile.read(min(STREAM_CHUNK_BYTES, remaining))
            if not piece:
                raise ClientBodyError("unexpected EOF reading chunk payload")
            conn.send(f"{len(piece):x}\r\n".encode("ascii"))
            conn.send(piece)
            conn.send(b"\r\n")
            remaining -= len(piece)
        crlf = rfile.read(2)
        if crlf != b"\r\n":
            raise ClientBodyError("missing CRLF after chunk")


class ProxyServer(ThreadingHTTPServer):
    daemon_threads = False
    block_on_close = True
    allow_reuse_address = True

    def __init__(
        self,
        server_address: tuple[str, int],
        upstream_host: str,
        upstream_port: int,
        blocked_fexps: frozenset[str],
        max_attempts: int = 4,
        stream_timeout: float = 20.0,
        passthrough_timeout: float = 60.0,
        client_timeout: float = 30.0,
        max_stream_response_bytes: int = MAX_STREAM_RESPONSE_BYTES,
        max_concurrent_streams: int = 8,
    ):
        self.upstream_host = upstream_host
        self.upstream_port = upstream_port
        self.blocked_fexps = blocked_fexps
        self.max_attempts = max(1, max_attempts)
        self.stream_timeout = stream_timeout
        self.passthrough_timeout = passthrough_timeout
        self.client_timeout = client_timeout
        self.max_stream_response_bytes = max(1, max_stream_response_bytes)
        self.stream_semaphore = threading.Semaphore(max(1, max_concurrent_streams))
        self.shutting_down = threading.Event()
        super().__init__(server_address, RetryProxyHandler)


class RetryProxyHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def setup(self) -> None:
        self.timeout = self.server.client_timeout
        super().setup()

    def log_message(self, format: str, *args) -> None:
        return

    def _log(self, message: str) -> None:
        print(f"retry-proxy: {message}", file=sys.stderr, flush=True)

    def _has_request_body_headers(self) -> bool:
        cl_values: list[str] = []
        for key, value in self.headers.items():
            kl = key.lower()
            if kl == "transfer-encoding":
                return True
            if kl == "content-length":
                cl_values.append(value)
        if not cl_values:
            return False
        if len(cl_values) == 1 and parse_content_length(cl_values[0]) == 0:
            return False
        return True
    def _open_upstream_get(
        self,
        path: str,
        req_headers: list[tuple[str, str]],
        timeout: float,
    ) -> tuple[http.client.HTTPConnection, http.client.HTTPResponse]:
        conn = http.client.HTTPConnection(
            self.server.upstream_host,
            self.server.upstream_port,
            timeout=timeout,
        )
        try:
            conn.putrequest("GET", path, skip_host=True, skip_accept_encoding=True)
            has_host = False
            for k, v in req_headers:
                kl = k.lower()
                if kl == "host":
                    has_host = True
                elif kl == "content-length":
                    continue
                conn.putheader(k, v)
            if not has_host:
                conn.putheader("Host", f"{self.server.upstream_host}:{self.server.upstream_port}")
            conn.putheader("Connection", "close")
            conn.endheaders()
            resp = conn.getresponse()
            return conn, resp
        except Exception:
            conn.close()
            raise

    def _open_upstream_passthrough(
        self,
        req_headers: list[tuple[str, str]],
        is_chunked_req: bool,
        content_length: int | None,
    ) -> tuple[http.client.HTTPConnection, http.client.HTTPResponse]:
        conn = http.client.HTTPConnection(
            self.server.upstream_host,
            self.server.upstream_port,
            timeout=self.server.passthrough_timeout,
        )
        try:
            conn.putrequest(self.command, self.path, skip_host=True, skip_accept_encoding=True)
            has_host = False
            for k, v in req_headers:
                kl = k.lower()
                if kl == "host":
                    has_host = True
                elif kl == "content-length":
                    continue
                conn.putheader(k, v)
            if not has_host:
                conn.putheader("Host", f"{self.server.upstream_host}:{self.server.upstream_port}")
            if is_chunked_req:
                conn.putheader("Transfer-Encoding", "chunked")
            elif content_length is not None:
                conn.putheader("Content-Length", str(content_length))
            conn.putheader("Connection", "close")
            conn.endheaders()
            if is_chunked_req:
                stream_chunked_body(self.rfile, conn)
            elif content_length is not None and content_length > 0:
                stream_fixed_body(self.rfile, conn, content_length)
            resp = conn.getresponse()
            return conn, resp
        except Exception:
            conn.close()
            raise

    def _send_buffered_response(
        self,
        status: int,
        reason: str,
        headers: list[tuple[str, str]],
        body: bytes,
        extra_headers: list[tuple[str, str]] | None = None,
    ) -> None:
        self.send_response_only(status, reason)
        has_date = False
        for k, v in filter_response_headers(headers, drop_content_length=True):
            if k.lower() == "date":
                has_date = True
            self.send_header(k, v)
        if not has_date:
            self.send_header("Date", self.date_time_string())
        if extra_headers:
            for k, v in extra_headers:
                self.send_header(k, v)
        if self.command != "HEAD" and status not in (204, 304):
            self.send_header("Content-Length", str(len(body)))
        if self.server.shutting_down.is_set():
            self.close_connection = True
            self.send_header("Connection", "close")
        self.end_headers()
        if self.command != "HEAD" and status not in (204, 304) and body:
            self.wfile.write(body)
        if self.server.shutting_down.is_set():
            self.close_connection = True

    def _stream_upstream_response(
        self,
        resp: http.client.HTTPResponse,
        prefix: bytes = b"",
        extra_headers: list[tuple[str, str]] | None = None,
    ) -> None:
        raw_headers = list(resp.getheaders())
        is_chunked_resp = any(k.lower() == "transfer-encoding" for k, _ in raw_headers)
        filtered_headers = filter_response_headers(raw_headers, drop_content_length=is_chunked_resp)
        expected_length = extract_content_length(filtered_headers)
        if expected_length is None:
            filtered_headers = [(k, v) for k, v in filtered_headers if k.lower() != "content-length"]
        no_body = self.command == "HEAD" or resp.status in (204, 304)

        self.send_response_only(resp.status, resp.reason)
        has_date = False
        for k, v in filtered_headers:
            if k.lower() == "date":
                has_date = True
            self.send_header(k, v)
        if not has_date:
            self.send_header("Date", self.date_time_string())
        if extra_headers:
            for k, v in extra_headers:
                self.send_header(k, v)
        if (not no_body and expected_length is None) or self.server.shutting_down.is_set():
            self.close_connection = True
            self.send_header("Connection", "close")
        self.end_headers()

        if no_body:
            if self.server.shutting_down.is_set():
                self.close_connection = True
            return

        bytes_sent = 0
        if prefix:
            self.wfile.write(prefix)
            bytes_sent += len(prefix)
        while True:
            chunk = resp.read1(STREAM_CHUNK_BYTES)
            if not chunk:
                break
            self.wfile.write(chunk)
            bytes_sent += len(chunk)

        if expected_length is not None and bytes_sent != expected_length:
            self._log(
                f"{self.command} {self.path} truncated upstream response "
                f"({bytes_sent}/{expected_length} bytes), closing client connection"
            )
            self.close_connection = True
        if self.server.shutting_down.is_set():
            self.close_connection = True

    def _handle_stream_request(self) -> None:
        req_headers = filter_request_headers(
            list(self.headers.items()),
            strip_accept_encoding=True,
        )
        last_result: tuple[int, str, list[tuple[str, str]], bytes] | None = None
        selected: tuple[int, str, list[tuple[str, str]], bytes, int] | None = None
        oversized: tuple[http.client.HTTPConnection, http.client.HTTPResponse, bytes, int] | None = None
        attempts_used = 0
        max_bytes = self.server.max_stream_response_bytes

        # Hold stream_semaphore through the client write so retained response buffers stay bounded under the 128Mi pod limit.
        with self.server.stream_semaphore:
            for attempt in range(1, self.server.max_attempts + 1):
                attempts_used = attempt
                conn = None
                keep_conn = False
                try:
                    conn, resp = self._open_upstream_get(
                        self.path,
                        req_headers,
                        timeout=self.server.stream_timeout,
                    )
                    status = resp.status
                    reason = resp.reason
                    resp_headers = list(resp.getheaders())
                    content_encoding = resp.getheader("Content-Encoding", "")
                    is_chunked_resp = any(k.lower() == "transfer-encoding" for k, _ in resp_headers)
                    no_body = status in (204, 304) or 100 <= status < 200
                    expected_len = None if (is_chunked_resp or no_body) else extract_content_length(resp_headers)
                    body = b"" if no_body else resp.read(max_bytes + 1)
                    if not no_body and len(body) > max_bytes:
                        self._log(
                            f"{self.path} response exceeded {max_bytes} bytes on attempt {attempt}, streaming through"
                        )
                        oversized = (conn, resp, body, attempt)
                        keep_conn = True
                        break
                    if expected_len is not None and len(body) < expected_len:
                        raise http.client.IncompleteRead(body, expected_len - len(body))
                except (OSError, http.client.HTTPException) as exc:
                    self._log(
                        f"{self.path} upstream error on attempt {attempt}/{self.server.max_attempts}: {exc}"
                    )
                    if last_result is not None:
                        status, reason, resp_headers, body = last_result
                        selected = (status, reason, resp_headers, body, attempt - 1)
                    break
                finally:
                    if conn is not None and not keep_conn:
                        conn.close()

                last_result = (status, reason, resp_headers, body)
                if status != 200 or not has_blocked_experiment(
                    body,
                    self.server.blocked_fexps,
                    content_encoding=content_encoding,
                ):
                    if attempt > 1:
                        self._log(f"{self.path} succeeded on attempt {attempt}/{self.server.max_attempts}")
                    selected = (status, reason, resp_headers, body, attempt)
                    break

                if attempt < self.server.max_attempts:
                    self._log(
                        f"{self.path} hit blocked fexp on attempt {attempt}/{self.server.max_attempts}, retrying"
                    )

            if oversized is None and selected is None and last_result is not None:
                self._log(
                    f"{self.path} exhausted {attempts_used} attempts with blocked fexp, returning last response"
                )
                status, reason, resp_headers, body = last_result
                selected = (status, reason, resp_headers, body, attempts_used)

            if oversized is not None:
                conn, resp, prefix, attempt = oversized
                try:
                    self._stream_upstream_response(
                        resp,
                        prefix=prefix,
                        extra_headers=[("X-Piped-Retry-Attempts", str(attempt))],
                    )
                except (OSError, http.client.HTTPException) as exc:
                    self._log(f"{self.path} oversized stream error: {exc}")
                    self.close_connection = True
                finally:
                    conn.close()
                return

            if selected is not None:
                status, reason, resp_headers, body, attempts = selected
                self._send_buffered_response(
                    status,
                    reason,
                    resp_headers,
                    body,
                    extra_headers=[("X-Piped-Retry-Attempts", str(attempts))],
                )
                return

        self._send_error_json(502, "upstream unavailable")

    def _handle_passthrough(self) -> None:
        te = self.headers.get("Transfer-Encoding", "")
        is_chunked_req = "chunked" in te.lower()
        content_length: int | None = None
        if not is_chunked_req:
            raw_cl = self.headers.get("Content-Length")
            if raw_cl is not None:
                content_length = parse_content_length(raw_cl)
                if content_length is None:
                    self._send_error_json(400, "malformed Content-Length")
                    return

        req_headers = filter_request_headers(list(self.headers.items()))
        conn = None
        headers_sent = False
        try:
            conn, resp = self._open_upstream_passthrough(
                req_headers,
                is_chunked_req=is_chunked_req,
                content_length=content_length,
            )
            headers_sent = True
            self._stream_upstream_response(resp)
        except ClientBodyError as exc:
            self._log(f"{self.command} {self.path} malformed request body: {exc}")
            if not headers_sent:
                self._send_error_json(400, "malformed request body")
            else:
                self.close_connection = True
        except (OSError, http.client.HTTPException) as exc:
            self._log(f"{self.command} {self.path} upstream error: {exc}")
            if not headers_sent:
                self._send_error_json(502, "upstream unavailable")
            else:
                self.close_connection = True
        finally:
            if conn is not None:
                conn.close()

    def _send_error_json(self, status: int, message: str) -> None:
        payload = json.dumps({"error": message}).encode("utf-8")
        self.send_response_only(status, http.client.responses.get(status, "Error"))
        self.send_header("Date", self.date_time_string())
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("Connection", "close")
        self.close_connection = True
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(payload)

    def _dispatch(self) -> None:
        if is_stream_request(self.command, self.path) and not self._has_request_body_headers():
            self._handle_stream_request()
        else:
            self._handle_passthrough()

    do_GET = _dispatch
    do_POST = _dispatch
    do_PUT = _dispatch
    do_PATCH = _dispatch
    do_DELETE = _dispatch
    do_OPTIONS = _dispatch
    do_HEAD = _dispatch


def main() -> None:
    listen_host = os.environ.get("LISTEN_HOST", "0.0.0.0")
    listen_port = int(os.environ.get("LISTEN_PORT", "8081"))
    upstream_host = os.environ.get("UPSTREAM_HOST", "127.0.0.1")
    upstream_port = int(os.environ.get("UPSTREAM_PORT", "8080"))
    blocked_fexps = parse_blocked_fexps(os.environ.get("BLOCKED_FEXPS", "52227522"))
    max_attempts = int(os.environ.get("MAX_ATTEMPTS", "4"))
    stream_timeout = float(os.environ.get("STREAM_TIMEOUT", "20"))
    passthrough_timeout = float(os.environ.get("PASSTHROUGH_TIMEOUT", "60"))
    client_timeout = float(os.environ.get("CLIENT_TIMEOUT", "30"))
    max_stream_response_bytes = int(
        os.environ.get("MAX_STREAM_RESPONSE_BYTES", str(MAX_STREAM_RESPONSE_BYTES))
    )
    max_concurrent_streams = int(os.environ.get("MAX_CONCURRENT_STREAMS", "8"))

    server = ProxyServer(
        (listen_host, listen_port),
        upstream_host=upstream_host,
        upstream_port=upstream_port,
        blocked_fexps=blocked_fexps,
        max_attempts=max_attempts,
        stream_timeout=stream_timeout,
        passthrough_timeout=passthrough_timeout,
        client_timeout=client_timeout,
        max_stream_response_bytes=max_stream_response_bytes,
        max_concurrent_streams=max_concurrent_streams,
    )

    def handle_signal(signum, _frame):
        print(f"retry-proxy: received signal {signum}, shutting down", file=sys.stderr, flush=True)
        server.shutting_down.set()
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)

    print(
        f"retry-proxy: listening on {listen_host}:{listen_port} -> {upstream_host}:{upstream_port} "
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

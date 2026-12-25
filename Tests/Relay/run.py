"""Offline integration check. Pass an FFmpeg executable as argv[1]."""
import collections, http.server, os, pathlib, subprocess, sys, tempfile, threading, time

root = pathlib.Path(__file__).resolve().parents[2]
os.chdir(root)
os.environ.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
counts = collections.Counter()
connections = collections.defaultdict(set)
lock = threading.Lock()

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        path = self.path.split('?', 1)[0].strip('/')
        parts = path.split('/')
        if len(parts) != 3 or '..' in parts:
            return self.send_error(404)
        fmt, host, name = parts
        with lock:
            counts[path] += 1
            attempt = counts[path]
            connections[path].add(self.client_address[1])
        if host == "during" and name == "s5.ts":
            print("Delayed segment request", counts[path], time.monotonic(), flush=True)
        if name == 'master.m3u8':
            body = b'#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\nindex.m3u8?signature=test%2B1\n'
        elif name == 'protected.m3u8':
            body = b'#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI="key"\n#EXTINF:2,\ns0.ts\n#EXT-X-ENDLIST\n'
        else:
            file = temp / fmt / name
            if not file.is_file():
                return self.send_error(404)
            body = file.read_bytes()
            if host == 'refreshed' and name == 'index.m3u8' and attempt > 1:
                body = body.replace(b's3.ts', b's3.ts?new=1')
            if host == 'refreshed' and name == 's3.ts' and '?new=1' not in self.path:
                return self.send_error(403)
            if host == 'primary':
                if name.startswith('s2.') and counts[path] == 1:
                    return self.send_error(503)
                if name.startswith('s4.'):
                    return self.send_error(503)
            if host == 'plretry' and name == 'index.m3u8' and attempt == 1:
                return self.send_error(503)
            if host == 'plfail' and name == 'index.m3u8':
                return self.send_error(503)
            if host == 'lowprobe' and name == 's4.ts':
                return self.send_error(503)
            if host == 'duplicate' and name == 's0.ts':
                time.sleep(0.5)
            if host == 'during' and name == 's5.ts':
                time.sleep(6)
            if host == 'slow' and name.startswith('s4.'):
                time.sleep(6)
            if host == 'wrong' and name.startswith('s0.'):
                body = body[:-1] + bytes([body[-1] ^ 1])
            if host == 'shifted' and name == 'index.m3u8':
                body = body.replace(b'#EXTINF:2.', b'#EXTINF:3.', 1)
        self.send_response(200)
        self.send_header('Content-Type', 'application/vnd.apple.mpegurl' if name.endswith('.m3u8') else 'video/mp2t' if fmt == 'ts' else 'video/mp4')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        try:
            if (host == 'session' and name == 's5.ts' and attempt == 1) or (host == 'limited' and name == 's1.ts') or (host == 'lowprobe' and name == 's1.ts' and attempt == 1):
                # HTTP 200 with ongoing traffic: a normal read timeout never fires.
                for pos in range(0, len(body), 32768):
                    self.wfile.write(body[pos:pos+32768])
                    self.wfile.flush()
                    time.sleep(1.55)
            else:
                self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

with tempfile.TemporaryDirectory() as d:
    temp = pathlib.Path(d)
    for fmt in ('ts','fmp4'):
        out = temp/fmt
        out.mkdir()
        subprocess.run([sys.argv[1],'-nostdin','-v','error','-f','lavfi','-i','testsrc2=size=320x180:rate=25',
                        '-f','lavfi','-i','sine=frequency=220:sample_rate=48000','-t','16','-c:a','aac',
                        '-c:v','libx264','-preset','ultrafast','-g','50','-sc_threshold','0','-f','hls',
                        '-hls_time','2','-hls_list_size','0','-hls_segment_type','mpegts' if fmt=='ts' else 'fmp4',
                        '-hls_segment_filename','s%d.'+('ts' if fmt=='ts' else 'm4s'),'index.m3u8'], cwd=out, check=True)
    (root/'build').mkdir(exist_ok=True)
    sources = sorted((root/'HDrezkaTV/Features/Player/Relay').glob('*.swift'))
    subprocess.run(['xcrun','swiftc','-swift-version','5','-DRELAY_TEST','-module-cache-path',root/'build'/'RelayModuleCache',
                    *sources,'Tests/Relay/Integration.swift','-o',temp/'relay'],check=True)
    with http.server.ThreadingHTTPServer(('127.0.0.1',0), Handler) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            subprocess.run([temp/'relay',str(server.server_port)],check=True,timeout=130)
        finally:
            server.shutdown()
            print('Requests',sorted(counts.items()),flush=True)
    for fmt,ext in [('ts','ts'),('fmp4','m4s')]:
        assert counts[f'{fmt}/primary/s2.{ext}'] == 2
        assert counts[f'{fmt}/backup/s4.{ext}'] == 1 + (1 if fmt == 'ts' else 0)
    assert 1 <= counts['ts/during/s5.ts'] <= 2
    assert counts['ts/rescue/s5.ts'] == 1
    assert not counts['ts/wrong/s4.ts'] and not counts['ts/shifted/s4.ts']

    assert counts['ts/session/s5.ts'] == 2
    assert len(connections['ts/session/s5.ts']) == 2
    assert counts['ts/session/s6.ts'] == 1
    assert counts['ts/limited/s1.ts'] == 2 and counts['ts/limited/s2.ts'] == 1
    assert counts['ts/refreshed/index.m3u8'] == 2
    assert counts['ts/duplicate/s0.ts'] == 1
    assert counts['ts/plretry/index.m3u8'] == 2
    assert counts['ts/plfail/index.m3u8'] == 1
    assert counts['ts/lowprobe/s1.ts'] == 2 and len(connections['ts/lowprobe/s1.ts']) == 2
    print('Independent session, shared slowdown, updated playlist, playlist retry/mirror, low-buffer fast probe and coalescing OK')

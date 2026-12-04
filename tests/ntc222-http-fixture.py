"""Loopback-only HTTP fixture with recorded request bodies (synthetic data)."""
import json
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import sys


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        data = self.rfile.read(int(self.headers['Content-Length']))
        with (work / 'http-requests').open('a') as out:
            out.write(json.dumps({'path': self.path, 'headers': dict(self.headers),
                                  'body': data.decode(), 'size': len(data)}) + '\n')
        status, response = 200, b'{"errcode":0}'
        if self.path.startswith('/feishu/'):
            route = self.path.split('/')[2]
            response = {
                'accepted': b'{"code":0}', 'legacy': b'{"StatusCode":0}',
                'rejected': b'{"code":9499,"msg":"synthetic-response-value"}',
                'mixed': b'{"StatusCode":0,"code":9499}', 'quoted': b'{"code":"0"}',
            }[route]
        elif self.path.startswith('/dingtalk/'):
            route = self.path.split('/')[2].split('?')[0]
            response = {'accepted': b'{"errcode":0}',
                        'rejected': b'{"errcode":310000,"errmsg":"synthetic-response-value"}',
                        'unknown': b'{"code":0}'}[route]
        elif self.path.startswith('/webhook/'):
            route = self.path.split('/')[2].split('?')[0]
            status, response = {
                'accepted': (202, b'not a platform acknowledgement'), 'empty': (204, b''),
                'redirect': (302, b''), 'bad-http': (503, b'synthetic-response-value'),
                'events': (503, b'synthetic-response-value') if (work / 'reject-webhook').exists() else (200, b''),
            }[route]
        elif self.path.startswith('/rejected'):
            response = b'{"errcode":93000,"errmsg":"synthetic-response-value"}'
        elif self.path.startswith('/redirect'):
            status = 302
        elif self.path.startswith('/bad-http'):
            status = 503
        elif self.path.startswith('/invalid'):
            response = b'not JSON'
        self.send_response(status)
        if status == 302:
            self.send_header('Location', '/followed')
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(response)))
        self.end_headers()
        self.wfile.write(response)

    def log_message(self, _format, *_args):
        pass


work = Path(sys.argv[1])
with HTTPServer(('127.0.0.1', 0), Handler) as server:
    (work / 'http-port').write_text(str(server.server_port) + '\n')
    server.serve_forever()

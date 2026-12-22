"""Harbor's copy-artifact API on top of a plain registry, and Dependency-Track's BOM upload, for test/act.sh.

POST /api/v2.0/projects/<project>/repositories/<repository>/artifacts?from=<project>/<repository>:<tag>
copies the image within the registry (with crane) and logs the request.
POST /api/v1/bom logs the project, the version and whether the BOM lists the fixture's gem (rake).
"""
import re
import subprocess
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, unquote, urlparse

REGISTRY, LOG = sys.argv[1], sys.argv[2]


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        url = urlparse(self.path)
        if url.path == '/api/v1/bom':
            self.bom()
            return
        parts = url.path.split('/')  # ['', 'api', 'v2.0', 'projects', p, 'repositories', r, 'artifacts']
        source = parse_qs(url.query).get('from', [''])[0]
        if parts[1:4] != ['api', 'v2.0', 'projects'] or not source or not self.headers.get('Authorization'):
            self.send_response(400)
            self.end_headers()
            return
        target = f'{REGISTRY}/{parts[4]}/{unquote(unquote(parts[6]))}:{source.rsplit(":", 1)[1]}'
        copy = subprocess.run(['docker', 'run', '--rm', '--network', 'host', 'gcr.io/go-containerregistry/crane',
                               'copy', f'{REGISTRY}/{source}', target], capture_output=True, text=True)
        with open(LOG, 'a') as log:
            log.write(f'copy {source} -> {target}: {copy.returncode}\n')
        self.send_response(201 if copy.returncode == 0 else 500)
        self.end_headers()

    def bom(self):
        body = self.rfile.read(int(self.headers['Content-Length']))
        fields = {k.decode(): v.decode() for k, v in re.findall(rb'name="(\w+)"\r\n\r\n([^\r]*)', body)}
        gems = 'yes' if b'pkg:gem/rake@' in body else 'no'
        with open(LOG, 'a') as log:
            log.write(f'bom {fields.get("projectName")} {fields.get("projectVersion")} gems={gems}\n')
        self.send_response(200 if self.headers.get('X-Api-Key') else 401)
        self.end_headers()

    def log_message(self, *args):
        pass


HTTPServer(('127.0.0.1', int(sys.argv[3])), Handler).serve_forever()

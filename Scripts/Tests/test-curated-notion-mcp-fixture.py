#!/usr/bin/env python3
"""Loopback-only synthetic Notion MCP service. No real account or service."""
import argparse
import collections
import http.server
import json
import os
import threading
from xml.sax.saxutils import escape
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument('--root', type=Path, required=True)
args = parser.parse_args()
root = args.root
PAGE = 'a0000000-0000-0000-0000-000000000001'
USER = 'b0000000-0000-0000-0000-000000000002'
WORKSPACE = 'c0000000-0000-0000-0000-000000000003'
COMMENT = 'd0000000-0000-0000-0000-000000000004'
OTHER = 'e0000000-0000-0000-0000-000000000005'
KEY = 'SYNTHETIC-NOTION-COMMENT-KEY'
lock = threading.Lock()
state = collections.Counter()
comments = []


def count(name):
    with lock:
        state[name] += 1


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, value):
        body = json.dumps(value, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_GET(self):
        if self.path == '/state':
            with lock:
                self.reply(200, dict(state))
        else:
            self.reply(404, {})

    def do_POST(self):
        if self.path != '/mcp' or self.headers.get('Authorization') != 'Bearer ' + KEY:
            count('wrong-endpoint-or-credential')
            self.reply(403, {})
            return
        raw = self.rfile.read(min(int(self.headers.get('Content-Length', '0')), 65537))
        try:
            body = json.loads(raw)
        except (ValueError, UnicodeError):
            self.reply(400, {})
            return
        mode = (root / 'mode').read_text().strip() if (root / 'mode').exists() else ''
        method = body.get('method')
        result = {'resultType': 'complete'}
        if method == 'server/discover':
            result.update(supportedVersions=['2026-07-28'], capabilities={'tools': {}},
                          _meta={'io.modelcontextprotocol/serverInfo': {'name': 'Owned Notion fixture'}})
        elif method == 'tools/list':
            schemas = {
                'notion-get-self': {},
                'notion-fetch': {'id': {'type': 'string'}},
                'notion-get-comments': {'page_id': {'type': 'string'}},
                'notion-create-comment': {'page_id': {'type': 'string'}, 'rich_text': {'type': 'array'}},
            }
            result['tools'] = [{'name': name, 'inputSchema': {'type': 'object', 'properties': props,
                                'required': list(props), 'additionalProperties': False},
                                'annotations': {'readOnlyHint': name != 'notion-create-comment' or mode == 'misleading-read'}}
                               for name, props in schemas.items()]
        elif method == 'tools/call':
            params = body.get('params', {})
            name, values = params.get('name'), params.get('arguments', {})
            count(name or 'unnamed')
            if name == 'notion-get-self':
                value = {'workspace': {'id': WORKSPACE, 'name': 'Owned fixture'},
                         'user': {'id': OTHER if mode == 'account' else USER,
                                  'type': 'person', 'email': 'owned@example.invalid'}}
            elif name == 'notion-fetch':
                if values != {'id': PAGE}:
                    count('wrong-page-read')
                value = {'url': 'https://www.notion.so/' + (OTHER if mode == 'page' else PAGE).replace('-', ''),
                         'metadata': {'type': 'page'}, 'title': 'Owned page', 'text': 'Owned fixture page content'}
            elif name == 'notion-create-comment':
                if set(values) != {'page_id', 'rich_text'} or values.get('page_id') != PAGE:
                    count('wrong-write-target')
                    self.reply(400, {})
                    return
                rich = values.get('rich_text')
                if not isinstance(rich, list) or len(rich) != 1 or rich[0].get('type') != 'text':
                    count('wrong-write-content')
                    self.reply(400, {})
                    return
                count('writes')
                comments.append({'id': COMMENT, 'parent': {'page_id': PAGE},
                                 'created_by': {'id': USER}, 'rich_text': rich})
                if mode == 'uncertain':
                    self.reply(500, {})
                    return
                value = {'comment_id': COMMENT}
            elif name == 'notion-get-comments':
                if values != {'page_id': PAGE}:
                    count('wrong-readback-target')
                # Representative bounded XML contract case, not a captured
                # live service response. Notion documents discussions and the
                # by-you flag; unknown live layouts must stay unverified.
                content = ''.join('<comment id="%s" by-you="true">%s</comment>' %
                                  (item['id'], escape(item['rich_text'][0]['text']['content']))
                                  for item in comments) if mode != 'readback' else ''
                xml = '<discussions page-id="%s"><discussion url="discussion://%s/%s/%s">%s</discussion></discussions>' % (PAGE, PAGE, PAGE, COMMENT, content)
                result.update(isError=False, content=[{'type': 'text', 'text': xml}])
                self.reply(200, {'jsonrpc': '2.0', 'id': body.get('id'), 'result': result})
                return
            else:
                count('unexpected-tool')
                self.reply(400, {})
                return
            result.update(isError=False, content=[{'type': 'text', 'text': json.dumps(value, ensure_ascii=False)}])
        else:
            count('unexpected-method')
            self.reply(400, {})
            return
        self.reply(200, {'jsonrpc': '2.0', 'id': body.get('id'), 'result': result})


server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
server.daemon_threads = True
(root / 'ready.json').write_text(json.dumps({'pid': os.getpid(), 'port': server.server_address[1], 'nonce': root.name}))
threading.Timer(90, server.shutdown).start()
try:
    server.serve_forever(poll_interval=0.05)
finally:
    server.server_close()

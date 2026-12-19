"""One local fixture for the macOS and Windows API clients. No provider credentials."""
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import json,sys

class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        if self.headers.get('Transfer-Encoding')=='chunked':
            body=bytearray()
            while True:
                n=int(self.rfile.readline().strip(),16)
                if not n: break
                body.extend(self.rfile.read(n))
                self.rfile.readline()
            data=json.loads(body)
        else:
            data=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        scenario=data['model']
        if scenario.startswith('fixture-'):
            case=scenario[8:]
            status=int(case) if case.isdigit() else 200
            body=b'{' if case=='invalid' else json.dumps(
                dict(content=[dict(type='text',text='partial')],stop_reason='max_tokens',
                     choices=[dict(message=dict(content='partial',reasoning_content='private'),finish_reason='length')])
                if case=='partial' else dict(error='fixture-only')).encode()
            self.send_response(status)
            self.send_header('Content-Type','application/json')
            self.send_header('Content-Length',str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        a=self.path=='/v1/messages'
        assert a or self.path=='/v1/chat/completions'
        assert data['model']=='gemini-4-neon'
        assert self.headers.get('x-api-key' if a else 'Authorization')==('fixture-only' if a else 'Bearer fixture-only')
        assert data['max_tokens']==768
        if a:
            assert 'response_format' not in data and 'reasoning_effort' not in data
        else:
            assert data['response_format']=={'type':'json_object'} and data['reasoning_effort']=='high'
            assert any(m['role']=='system' and 'JSON' in m['content'] for m in data['messages'])
        messages=data['messages']
        assert 'private' not in str(messages)
        assert any(m['role']=='user' and '931' in str(m['content']) for m in messages)
        assert any(m['role']=='assistant' and 'Принято' in str(m['content']) for m in messages)
        assert any(m['role']=='user' and m['content']=='Код?' for m in messages)
        call=any(m['role']=='tool' or 'tool_result' in str(m) for m in messages)
        if call: assert 'on-disk-745' in str(messages[-1])
        inp=dict(path='test.txt')
        answer='931 · on-disk-745 · fixture-only'
        if a:
            result=dict(content=[dict(type='text',text=answer)] if call else [dict(type='tool_use',id='c',name='read_file',input=inp)],stop_reason='end_turn' if call else 'tool_use',usage=dict(input_tokens=2,output_tokens=1))
        else:
            msg=dict(role='assistant',content=answer) if call else dict(role='assistant',tool_calls=[dict(id='c',type='function',function=dict(name='read_file',arguments=json.dumps(inp)))])
            result=dict(thought_summary="Summary fixture-only",choices=[dict(message=msg,finish_reason='stop' if call else 'tool_calls')],usage=dict(prompt_tokens=2,completion_tokens=1))
        body=json.dumps(result).encode()
        self.send_response(200)
        self.send_header('Content-Type','application/json')
        self.send_header('Content-Length',str(len(body)))
        self.end_headers()
        self.wfile.write(body)
with HTTPServer(('127.0.0.1',0),Handler) as server:
    Path(sys.argv[1]).write_text(f'http://127.0.0.1:{server.server_port}/v1')
    server.serve_forever()

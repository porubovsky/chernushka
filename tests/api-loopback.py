"""One local fixture for the macOS and Windows API clients. No provider credentials."""
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import json,sys,time

class Handler(BaseHTTPRequestHandler):
    def live(self, data):
        anthropic = self.path == '/v1/messages'
        assert anthropic or self.path == '/v1/chat/completions'
        result = any(m.get('role') == 'tool' or
                     (isinstance(m.get('content'), list) and
                      any(b.get('type') == 'tool_result' for b in m['content']))
                     for m in data['messages'])
        tool = data['model'] == 'fixture-live-tools' and not result
        if tool:
            for t in data["tools"]:
                assert "progress" in (t["input_schema"] if anthropic else t["function"]["parameters"])["properties"]
            assert {t.get("function",t)["name"] for t in data["tools"]} == {"read_file","list_files"}
        if result:
            assert "on-disk-745" in str(data["messages"][-1])
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream; charset=utf-8')
        self.send_header('Connection', 'close')
        self.end_headers()
        self.close_connection = True

        def send(obj):
            event = 'event: ' + obj['type'] + '\n' if anthropic else ''
            payload = obj if isinstance(obj, str) else json.dumps(obj)
            self.wfile.write(f'{event}data: {payload}\n\n'.encode())
            self.wfile.flush()

        def chunk(delta, finish=None):
            send(dict(choices=[dict(index=0, delta=delta, finish_reason=finish)]))

        def text(value):
            if anthropic:
                send(dict(type='content_block_delta', index=0, delta=dict(type='text_delta', text=value)))
            else:
                chunk(dict(content=value))

        if anthropic:
            send(dict(type='message_start', message=dict(id='msg_c', type='message', role='assistant',
                      model=data['model'], content=[], usage=dict(input_tokens=2, output_tokens=0))))
            block = dict(type='tool_use', id='c', name='read_file', input={}) if tool else dict(type='text', text='')
            send(dict(type='content_block_start', index=0, content_block=block))
        else:
            chunk(dict(role='assistant'))
        if tool:
            for i, part in enumerate(('{"progress":"Checking files","path":"te', 'st.txt"}')):
                if anthropic:
                    send(dict(type='content_block_delta', index=0,
                              delta=dict(type='input_json_delta', partial_json=part)))
                else:
                    call = dict(index=0, function=dict(arguments=part))
                    if i == 0:
                        call.update(id='c', type='function')
                        call['function']['name'] = 'read_file'
                    chunk(dict(tool_calls=[call]))
        else:
            if not anthropic:
                chunk(dict(reasoning_summary='Visible summary'))
            text('First')
            if data['model'] == 'fixture-broken':
                return
            time.sleep(1)
            text(' answer')
        if anthropic:
            send(dict(type='content_block_stop', index=0))
            send(dict(type='message_delta', delta=dict(stop_reason='tool_use' if tool else 'end_turn'),
                      usage=dict(output_tokens=1)))
            send(dict(type='message_stop'))
        else:
            chunk({}, 'tool_calls' if tool else 'stop')
            send(dict(choices=[], usage=dict(prompt_tokens=2, completion_tokens=1, total_tokens=3)))
            send('[DONE]')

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
        if data.get('stream') is True and scenario in ('fixture-live', 'fixture-broken', 'fixture-live-tools'):
            return self.live(data)
        if scenario in ('role-planner','role-worker'):
            assert 'tools' not in data or not data['tools']
            assert len(data['messages'])==1
            if scenario=='role-planner':
                assert self.path=='/v1/chat/completions'
                answer=json.dumps({'tasks':[{'slot':1,'task':'verify syntax'}]})
                reply={'choices':[{'message':{'content':answer},'finish_reason':'stop'}]}
            else:
                assert self.path=='/v1/messages'
                text=data['messages'][0]['content']
                assert 'verify syntax' in text and 'private-input' not in text
                reply={'content':[{'type':'text','text':'validated'}],'stop_reason':'end_turn'}
            body=json.dumps(reply).encode()
            self.send_response(200)
            self.send_header('Content-Type','application/json')
            self.send_header('Content-Length',str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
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

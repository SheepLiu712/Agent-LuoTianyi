"""Offline authenticated settings API fixture; never contacts public/paid services."""
import argparse, json, os, socket, subprocess, tempfile, threading, base64, hashlib, struct, time, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
PROJECT=Path(__file__).resolve().parents[1]
SLOW_SCRIPTS={'res://tests/ui/test_logout_confirmation.gd','res://tests/test_application_drafts.gd'}
def timeout_for(script,gpu,override):
    if override and override>0: return override
    base=180 if script in SLOW_SCRIPTS else 60
    return max(base,180) if gpu else base
def check_result(result, output, errors, script, writes):
    if result.returncode != 0 or 'ERROR:' in output or 'FAIL:' in output or ': FAIL' in output or ': PASS' not in output or errors: raise RuntimeError(str(errors) or f'feature test failed (exit {result.returncode})')
    if script.endswith('test_preferences.gd'): assert 'merge' in writes

def run(godot,script,gpu=False,timeout=None):
    reads, writes, errors = {}, {}, []
    dynamics_read = [False]
    provider_calls=[]
    delegated=[]
    sse_stats={}
    sse_lock=threading.Lock()
    from support.interop_crypto import server_crypto
    crypto=server_crypto(); crypto.generate_keys()
    class Handler(BaseHTTPRequestHandler):
        protocol_version='HTTP/1.1'
        def log_message(self,*args): pass
        def reply(self,status,data):
            self.close_connection=True
            body=json.dumps(data).encode(); self.send_response(status); self.send_header('Content-Type','application/json'); self.send_header('Content-Length',str(len(body))); self.end_headers()
            try: self.wfile.write(body)
            except (BrokenPipeError,ConnectionResetError,ConnectionAbortedError): pass
        def read_packet(self):
            head=self.rfile.read(2)
            if len(head)<2 or head[0]&15==8: return None
            size=head[1]&127
            if size==126: size=struct.unpack('!H',self.rfile.read(2))[0]
            if size==127: size=struct.unpack('!Q',self.rfile.read(8))[0]
            assert size<65536
            mask=self.rfile.read(4); body=self.rfile.read(size)
            return json.loads(bytes(value^mask[i%4] for i,value in enumerate(body)))

        def send_packet(self, response):
            encoded=json.dumps(response).encode()
            header=bytes([129,len(encoded)]) if len(encoded)<126 else (bytes([129,126])+struct.pack('!H',len(encoded)) if len(encoded)<65536 else bytes([129,127])+struct.pack('!Q',len(encoded)))
            self.wfile.write(header+encoded);self.wfile.flush()

        def reply_to_text(self, packet, username):
            if username=='visual':
                from support.wave_samples import tone
                messages=[{'type':'server_ack','payload':{'ok':True},'reply_to':packet['client_msg_id']},
                          {'type':'agent_message','payload':{'uuid':'redesign-voice','text':'辛苦啦，先让自己休息一下吧。\n我在这里陪着你，想说什么都可以。','audio':base64.b64encode(tone(2.4)).decode(),'is_final_package':True,'expression':'微笑脸'}}]
                for response in messages: self.send_packet(response)
                return
            if 'text-purpose' not in packet['payload'].get('llm_mode',{}).get('types',[]): errors.append('missing model advertisement')
            response={'type':'llm_request','payload':{'request_id':'ws-delegate','type':'text-purpose','model_kind':'llm','prompt':'offline ws','params':{},'use_json':True,'enable_thinking':False}}
            encoded=json.dumps(response).encode(); self.wfile.write(bytes([129,126])+struct.pack('!H',len(encoded))+encoded); self.wfile.flush(); return

        def serve_websocket(self):
            self.send_response(101); self.send_header('Upgrade','websocket'); self.send_header('Connection','Upgrade')
            self.send_header('Sec-WebSocket-Accept',base64.b64encode(hashlib.sha1((self.headers['Sec-WebSocket-Key']+'258EAFA5-E914-47DA-95CA-C5AB0DC85B11').encode()).digest()).decode()); self.end_headers()
            self.connection.settimeout(3)
            username = None
            try:
                while True:
                    packet = self.read_packet()
                    if packet is None: break
                    if packet['type']=='user_auth': username=packet['payload']['username']
                    if packet['type']=='llm_response': delegated.append(packet['payload']); continue
                    if packet['type']=='user_text':
                        self.reply_to_text(packet, username); continue
                    if packet['type'] not in ('user_auth','hb_ping'): continue
                    response={'type':'auth_ok' if packet['type']=='user_auth' else 'hb_pong','payload':{}}
                    encoded=json.dumps(response).encode(); self.wfile.write(bytes([129,len(encoded)])+encoded); self.wfile.flush()
                    if packet['type']=='user_auth':
                        self.send_packet({'type':'chat.ready','payload':{'character_id':'luotianyi',
                            'interaction_id':'fixture-' + username,'schema_version':1}})
            except (OSError,ConnectionError): pass
            self.close_connection=True
            return

        def reply_provider(self, data):
            provider_calls.append(data)
            if self.headers.get('Authorization')!='Bearer SYNTHETIC_KEY': errors.append('supplier key mismatch')
            if data.get('stream') is not False: errors.append('supplier must be nonstreaming')
            if data.get('model')=='slow': time.sleep(.8)
            if data.get('model')=='error': self.reply(503,{'error':'PRIVATE_PROVIDER_BODY'}); return
            self.reply(200,{'choices':[{'message':{'content':'bad-json' if data.get('model')=='bad-json' else '{"answer":"ok"}'}}],'usage':{'total_tokens':3,'private':'DO_NOT_RETURN'}}); return

        def sse_event(self, payload):
            return ('data: '+json.dumps(payload,ensure_ascii=False)+'\n\n').encode('utf-8')

        def sse_delta(self, text):
            return self.sse_event({'choices':[{'index':0,'delta':{'content':text}}]})

        def reply_sse(self, data):
            model=str(data.get('model',''))
            with sse_lock:
                entry=sse_stats.setdefault(model,{'requests':0,'written':0,'aborted':False,
                    'aborted_at':-1,'closed_by_client':False,'auth':[],'stream_options':None})
                entry['requests']+=1
            entry['auth'].append(self.headers.get('Authorization'))
            entry['stream_options']=data.get('stream_options')
            done=self.sse_event
            chunks=[]
            if model=='stream-basic':
                chunks=[(self.sse_delta(part),0.01) for part in 'Alpha']+[(done({'choices':[],'usage':{'total_tokens':5}}),0)]
            elif model=='stream-split':
                blob=self.sse_delta('你好')
                split=blob.find('你'.encode('utf-8'))+1
                chunks=[(self.sse_delta('前半'),0.02),(blob[:split],0.05),(blob[split:],0.02),
                        (self.sse_delta('后半'),0.02),(done({'choices':[],'usage':{'total_tokens':4}}),0)]
            elif model=='stream-usage':
                chunks=[(self.sse_delta('hi'),0.02),
                        (done({'choices':[],'usage':{'prompt_tokens':3,'completion_tokens':2,'total_tokens':5}}),0)]
            elif model in ('stream-cancel','stream-late'):
                chunks=[(self.sse_delta('tick-%d'%index),0.025) for index in range(40)]+[(done({'choices':[]}),0)]
            else:
                chunks=[(self.sse_delta('first'),0.01),(self.sse_delta('second'),0)]
            length=1000000 if model=='stream-drop' else sum(len(chunk) for chunk,_ in chunks)
            self.close_connection=True
            self.send_response(200)
            self.send_header('Content-Type','text/event-stream; charset=utf-8')
            self.send_header('Cache-Control','no-cache')
            self.send_header('Content-Length',str(length))
            self.send_header('Connection','close')
            self.end_headers()
            try:
                for index,(chunk,delay) in enumerate(chunks):
                    self.wfile.write(chunk); self.wfile.flush()
                    if model=='stream-drop' and index==0:
                        break
                    with sse_lock:
                        entry['written']=index+1
                    if delay: time.sleep(delay)
            except (BrokenPipeError,ConnectionResetError,ConnectionAbortedError,OSError):
                with sse_lock:
                    entry['aborted']=True
                    entry['aborted_at']=index
                return
            if model=='stream-drop':
                try: self.connection.shutdown(socket.SHUT_RDWR)
                except OSError: pass
                return
            try:
                self.connection.settimeout(0.3)
                if self.connection.recv(1)==b'':
                    with sse_lock: entry['closed_by_client']=True
            except (ConnectionResetError,ConnectionAbortedError,OSError):
                with sse_lock: entry['closed_by_client']=True
            except socket.timeout:
                pass

        def reply_preferences(self, user):
            reads[user]=reads.get(user,0)+1
            if user=='ui_retry':
                time.sleep(.8)
                if reads[user]==1: self.reply(503,{}); return
            if user=='fail_load': self.reply(503,{}); return
            prefs={'relationship':'知己','speaking_style':'' if reads[user]==1 else '文静恬淡','personality_traits':['真诚','安静'],'#sym:personality_text':'old ignored','custom_context':'original','unknown':'old' if reads[user]==1 else 'new'}
            if user=='legacy': prefs.pop('personality_traits'); prefs['#sym:personality_text']='开朗，认真'
            self.reply(200,{'preferences':prefs}); return

        def write_preferences(self, user, data):
            if user in ('slow_save','ui_retry'): time.sleep(.4)
            if user=='fail_once' and user not in writes:
                writes[user] = None
                self.reply(503,{})
                return
            if user=='fail_load': errors.append('overwrote despite failed load')
            if user=='fail_save': self.reply(503,{}); return
            prefs=data['preferences']; writes[user]=prefs
            self.check_merged_preferences(user, prefs)
            self.reply(200,{'status':'success'}); return

        def check_merged_preferences(self, user, prefs):
            if user=='merge':
                if prefs.get('unknown')!='new' or prefs.get('speaking_style')!='文静恬淡' or prefs.get('relationship')!='' or prefs.get('personality_traits')!=['温柔','认真','活泼','诚实']:
                    errors.append('preference merge or trait mismatch')
                if prefs.get('#sym:personality_text')!='温柔，认真，活泼，诚实': errors.append('legacy personality not synchronized')

        def reply_unread(self):
            self.reply(200,{'unread_count':0 if dynamics_read[0] else 123,'has_unread':not dynamics_read[0],'unread_dynamic_count':0 if dynamics_read[0] else 1,'unread_comment_count':0 if dynamics_read[0] else 122,'last_read_dynamic_at':None,'last_read_comment_at':None})

        def do_GET(self):
            if self.path=='/sse-stats':
                with sse_lock:
                    self.reply(200,sse_stats)
                return
            if self.path == '/slow/auth/public_key':
                time.sleep(.5)
                self.reply(200,{'public_key':crypto.get_public_key_pem()}); return
            if self.path.startswith('/dynamics/unread?'): self.reply_unread(); return
            if self.path.startswith('/dynamics?'):
                self.reply(200,{'items':[{'id':'visual-post','author_type':'agent','author_name':'洛天依','content':'今天也一起慢慢来吧。\n忙完以后，记得留一点时间给自己。','created_at':'2026-09-19 18:30:00','allow_comment':True,'comment_count':1,'visibility':'private'}],'has_more':False,'next_cursor':None}); return
            if self.path.startswith('/dynamics/visual-post/comments?'):
                self.reply(200,{'items':[{'id':'visual-comment','dynamic_id':'visual-post','author_type':'user','author_name':'测试用户','content':'好呀，晚点一起聊聊。','parent_comment_id':None,'created_at':'2026-09-19 18:31:00'}],'has_more':False,'next_cursor':None}); return
            if self.path=='/provider-stats': self.reply(200,{'calls':provider_calls,'delegated':delegated}); return
            if self.path=='/llm/client-model-types':
                self.reply(200,{'types':[{'id':'text-purpose','name':'文本用途','description':'local fixture','model_kind':'llm','requires_json':True,'requires_thinking':False},{'id':'vision-purpose','name':'图像用途','description':'local fixture','model_kind':'vlm','requires_json':False,'requires_thinking':False}]}); return
            if self.path=='/chat_ws':
                self.serve_websocket(); return
            if self.path.startswith('/history/state?'):
                self.reply(200,{'user_id':'ui-uuid','character_id':'luotianyi','history_epoch':'feature-epoch','latest_index':0}); return
            if self.path.startswith('/history?'):
                self.reply(200,{'history_epoch':'feature-epoch','snapshot_latest_index':0,'items':[],
                    'covered_range':{'after_index':0,'through_index':0},'has_more':False,'next_boundary':None}); return
            self.reply(200,{'public_key':crypto.get_public_key_pem()}) if self.path=='/auth/public_key' else self.reply(404,{})
        def reply_login(self, data):
            if data.get('username')=='visual_busy': time.sleep(.4)
            if data.get('username')=='reject': self.reply(401,{}); return
            self.reply(200,{'user_id':'ui-uuid','login_token':'login-test','message_token':'message-test'}); return

        def do_POST(self):
            data=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
            if self.path.endswith('/chat/completions'):
                if data.get('stream') is True:
                    self.reply_sse(data); return
                self.reply_provider(data); return
            if self.path=='/auth/login':
                self.reply_login(data); return
            if self.path=='/auth/auto_login':
                if data.get('token') not in ('login-test','login-rotated'):
                    self.reply(401,{}); return
                self.reply(200,{'user_id':'ui-uuid','login_token':'login-rotated','message_token':'message-test'}); return
            user=data.get('username')
            if data.get('token')!='message-test': errors.append('wrong preference token'); self.reply(401,{}); return
            if self.path=='/dynamics/read': dynamics_read[0]=True; self.reply(200,{'ok':True}); return
            if self.path=='/preference/get':
                self.reply_preferences(user); return
            if self.path=='/preference/overwrite':
                self.write_preferences(user, data); return
            self.reply(404,{})
    server=ThreadingHTTPServer(('127.0.0.1',0),Handler); thread=threading.Thread(target=server.serve_forever,daemon=True); thread.start()
    try:
        with tempfile.TemporaryDirectory(prefix='agentluo-feature-') as isolated:
            appdata=os.path.join(isolated,'appdata'); local_appdata=os.path.join(isolated,'local_appdata')
            os.makedirs(appdata); os.makedirs(local_appdata)
            started=time.time()
            result=subprocess.run([godot,*([] if gpu else ['--headless']),'--path',str(PROJECT),'--script',script],env={**os.environ,'APPDATA':appdata,'LOCALAPPDATA':local_appdata,'GODOT_TEST_PYTHON':sys.executable,'GODOT_TEST_SERVER':f'http://127.0.0.1:{server.server_port}'},capture_output=True,text=True,encoding='utf8',errors='replace',timeout=timeout_for(script,gpu,timeout))
        output=result.stdout+result.stderr
        print(output)
        print(f'Elapsed: {time.time()-started:.1f}s')
        check_result(result, output, errors, script, writes)
    finally: server.shutdown(); server.server_close(); thread.join(2)
    print('Offline feature API: PASS')
if __name__=='__main__':
    parser=argparse.ArgumentParser(); parser.add_argument('--godot',required=True); parser.add_argument('--script',default='res://tests/test_preferences.gd'); parser.add_argument('--gpu',action='store_true'); parser.add_argument('--timeout',type=int,default=0); args=parser.parse_args(); run(args.godot,args.script,args.gpu,args.timeout)

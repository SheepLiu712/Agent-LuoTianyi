"""Offline real HTTP/WS history contract; no public server or account data."""
import argparse, asyncio, json, os, struct, zlib, base64, tempfile
from pathlib import Path
from aiohttp import web
PROJECT = Path(__file__).resolve().parents[1]
def check_result(proc, text, errors, script, requests, image_calls, order):
    if proc.returncode != 0 or 'ERROR:' in text or 'FAIL:' in text or ': FAIL' in text or ': PASS' not in text or errors:
        raise RuntimeError(str(errors) or f'Godot history test failed (exit {proc.returncode})')
    check_requests(script, requests, image_calls, order)

def check_requests(script, requests, image_calls, order):
    if script.endswith('test_history_sync.gd'):
        check_sync_requests(requests, order)
    elif script.endswith('test_history_media.gd'):
        assert image_calls.get(('images','sample')) == 1, 'cache re-downloaded'
        assert image_calls.get(('other','sample')) == 1, 'account isolation not exercised'

def check_sync_requests(requests, order):
    expected = {'normal':[-1], 'late_fail':[-1,90,90,90], 'duplicate':[-1,90], 'skip':[-1,-1]}
    for user, sequence in expected.items():
        if requests.get(user) != sequence: raise AssertionError(f'{user} request sequence: {requests}')
    assert requests.get('state:state_fail') == [None, None], 'failed summary retried without user action'
    assert requests.get('state_fail') == [-1], 'history page requested before summary retry'
    assert order.get('normal') == ['state', 'history'], 'history request preceded state validation'

async def run(godot, script, gpu=False):
    errors, requests, opened, order = [], {}, set(), {}
    image_calls = {}
    def chunk(tag, data):
        return struct.pack('!I',len(data))+tag+data+struct.pack('!I',zlib.crc32(tag+data))
    png = b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('!2I5B',2,2,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(b'\0\x66\xcc\xff\x66\xcc\xff'*2))+chunk(b'IEND',b'')
    async def image(request):
        data=await request.json()
        if set(data) != {'username','token','uuid'} or data['token'] != 'message-test':
            errors.append('image protocol mismatch')
            return web.Response(status=400)
        key=(data['username'],data['uuid']); image_calls[key]=image_calls.get(key,0)+1
        if data['uuid']=='slow': await asyncio.sleep(.3)
        return web.Response(body=b'broken' if data['uuid']=='broken' and image_calls[key]==1 else png,content_type='image/png')
    def history_rows(user, start, stop):
        rows = [{'uuid':f'history-{i}','index':i+1,'media':[],'content':f'{user} record {i}','source':'agent' if i%2 else 'user','timestamp':float(i),'type':'text'} for i in range(start,stop)]
        for row in rows:
            if row['uuid']=='history-116': row.update(type='image',content='C:\\old-device\\private-image.png')
        return rows

    def history_response(user, end):
        stop = {-1: 120}.get(end, end)
        start = max(0,stop-30)
        rows = history_rows(user, start, stop)
        if user == 'invalid': start = -2
        if user == 'duplicate' and end == 90: rows[-1]['uuid'] = 'history-119'
        if end == -1: opened.add(user)
        return web.json_response({'history_epoch':'epoch-'+user,'snapshot_latest_index':120,
            'items':rows,'covered_range':{'after_index':start,'through_index':stop},
            'has_more':start>0,'next_boundary':start if start>0 else None})

    def history_user(request):
        token=request.headers.get('Authorization','')
        assert token.startswith('Bearer message-test')
        return token.split(':',1)[1] if ':' in token else ('send-image' if script.endswith('test_image_sending.gd') else 'images')

    async def history_state(request):
        try:
            user=history_user(request)
            order.setdefault(user, []).append('state')
            assert dict(request.query)=={'character_id':'luotianyi'}
            seen = requests.setdefault('state:'+user, [])
            seen.append(None)
            if user == 'state_fail' and len(seen) == 1:
                return web.json_response({'detail':'synthetic state failure'},status=503)
            return web.json_response({'user_id':user,'character_id':'luotianyi','history_epoch':'epoch-'+user,'latest_index':120})
        except AssertionError:
            errors.append('history state protocol mismatch')
            return web.json_response({},status=400)

    def history_failure(user, end, seen):
        # 抓取器对 5xx 自动重试一次，因此显式失败需要连续两次错误。
        if user in ('first_fail','skip') and end == -1 and seen.count(-1) <= 2:
            return web.json_response({'detail':'synthetic failure'},status=503)
        if user == 'late_fail' and end == 90 and seen.count(90) <= 2:
            return web.json_response({},status=503)
        return None

    def page_boundary(request, user):
        assert set(request.query) == {'protocol_version','character_id','history_epoch','after_index','through_index','limit','direction'}
        assert request.query['protocol_version']=='2' and request.query['limit']=='30'
        assert request.query['character_id']=='luotianyi' and request.query['history_epoch']=='epoch-'+user
        assert request.query['after_index']=='0' and request.query['direction']=='desc'
        through=int(request.query['through_index'])
        assert 0<=through<=120
        return -1 if through==120 else through

    async def history(request):
        try:
            user=history_user(request)
            order.setdefault(user, []).append('history')
            end=page_boundary(request, user)
            return await serve_history(user, end)
        except AssertionError:
            errors.append('history protocol mismatch')
            return web.json_response({},status=400)

    async def serve_history(user, end):
        seen = requests.setdefault(user, [])
        seen.append(end)
        await asyncio.sleep(.25 if end == -1 else .05)
        failure = history_failure(user, end, seen)
        return failure if failure is not None else history_response(user, end)
    async def receive_image(ws, user, value, payload):
        if user not in opened: errors.append('image sent before first history boundary')
        if payload.get('mime_type') != 'image/png' or 'image_client_path' in payload or not base64.b64decode(payload.get('image_base64','')).startswith(b'\x89PNG\r\n\x1a\n'):
            errors.append('invalid image payload')
        if payload.get('llm_mode') != {'types': [], 'stream': True}: errors.append('missing image model capabilities')
        await ws.send_json({'type':'server_ack','reply_to':value['client_msg_id'],'payload':{'ok':True}})

    async def websocket(request):
        ws = web.WebSocketResponse()
        await ws.prepare(request)
        user = None
        async for msg in ws:
            value = json.loads(msg.data)
            kind, payload = value['type'], value['payload']
            if kind == 'user_auth':
                user=payload['username']
                if payload['token'] not in ('message-test','message-test:'+user): errors.append('wrong WS token')
                await ws.send_json({'type':'auth_ok','payload':{}})
                await ws.send_json({'type':'chat.ready','payload':{'character_id':'luotianyi',
                    'interaction_id':'fixture-' + user,'schema_version':1}})
            elif kind == 'hb_ping':
                await ws.send_json({'type':'hb_pong','payload':{'ping_id':payload['ping_id']}})
            elif kind == 'user_text':
                if user not in opened and user != 'skip': errors.append('business sent before first history boundary')
                await ws.send_json({'type':'server_ack','reply_to':value['client_msg_id'],'payload':{'ok':True}})
                await ws.send_json({'type':'agent_message','payload':{'uuid':'history-119','text':'live reply','is_final_package':True}})
            elif kind == 'user_image':
                await receive_image(ws, user, value, payload)
            elif kind in ('user_image_selecting', 'user_image_selecting_cancel'):
                await ws.send_json({'type':'server_ack','reply_to':value['client_msg_id'],'payload':{'ok':True}})
        return ws
    app=web.Application()
    app.router.add_get('/history',history)
    app.router.add_get('/history/state',history_state)
    app.router.add_get('/chat_ws',websocket)
    app.router.add_post('/get_image',image)
    runner=web.AppRunner(app,access_log=None)
    await runner.setup()
    site=web.TCPSite(runner,'127.0.0.1',0)
    await site.start()
    port=site._server.sockets[0].getsockname()[1]
    try:
        with tempfile.TemporaryDirectory(prefix='agentluo-history-') as isolated:
            appdata = os.path.join(isolated, 'appdata')
            local_appdata = os.path.join(isolated, 'local_appdata')
            os.makedirs(appdata)
            os.makedirs(local_appdata)
            proc=await asyncio.create_subprocess_exec(godot,*([] if gpu else ['--headless']),'--path',str(PROJECT),'--script',script,env={**os.environ,'APPDATA':appdata,'LOCALAPPDATA':local_appdata,'GODOT_TEST_SERVER':f'http://127.0.0.1:{port}'},stdout=asyncio.subprocess.PIPE,stderr=asyncio.subprocess.PIPE)
            try: out,err=await asyncio.wait_for(proc.communicate(),40)
            except asyncio.TimeoutError:
                proc.kill(); await proc.wait(); raise
        text=(out+err).decode('utf8',errors='replace')
        print(text)
        check_result(proc, text, errors, script, requests, image_calls, order)
        print('HTTP + WebSocket history: PASS')
    finally: await runner.cleanup()
if __name__=='__main__':
    parser=argparse.ArgumentParser(); parser.add_argument('--godot',required=True); parser.add_argument('--script',default='res://tests/test_history_sync.gd')
    parser.add_argument('--gpu', action='store_true')
    args=parser.parse_args(); asyncio.run(run(args.godot,args.script,args.gpu))

#!/usr/bin/env python3
"""Integration test: creates one temporary reminder, moves it, then deletes it."""
import json, subprocess, sys, uuid, urllib.request, threading, queue, time
from pathlib import Path
binary = sys.argv[1] if len(sys.argv) > 1 else str(Path(__file__).parent / '.build/release/apple-events-mcp')
repo = Path(sys.argv[2]) if len(sys.argv) > 2 and sys.argv[1] == '--http-repo' else None
p = None if repo else subprocess.Popen([binary], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
lines = queue.Queue()
if p:
    def read_lines():
        for line in p.stdout:
            lines.put(line)
        lines.put(None)
    threading.Thread(target=read_lines, daemon=True).start()
seq = 0

def request(method, params):
    global seq
    seq += 1
    payload = dict(jsonrpc='2.0', id=seq, method=method, params=params)
    if repo:
        config = json.loads((repo / 'config.json').read_text())
        token = json.loads((repo / 'tokens.json').read_text())[0]
        req = urllib.request.Request(f"http://127.0.0.1:{config['port']}/mcp", data=json.dumps(payload).encode(), headers={'Content-Type':'application/json', 'Authorization':'Bearer '+token})
        with urllib.request.urlopen(req, timeout=30) as response:
            return json.load(response)
    p.stdin.write(json.dumps(payload)+'\n')
    p.stdin.flush()
    deadline = time.monotonic() + 30
    while True:
        remaining = deadline - time.monotonic()
        try:
            line = lines.get(timeout=max(0, remaining))
        except queue.Empty:
            raise TimeoutError('MCP did not respond within 30 seconds; check macOS access prompts')
        if not line:
            break
        try:
            response = json.loads(line)
        except ValueError:
            continue
        if response.get('id') == seq:
            return response
    raise RuntimeError('Server exited: '+p.stderr.read())

def call(name, **args):
    response = request('tools/call', dict(name=name, arguments=args))
    if 'error' in response:
        raise RuntimeError(response['error'])
    result = json.loads(response['result']['content'][0]['text'])
    if result.get('success') is False:
        raise RuntimeError(result.get('error'))
    return result

def rejected(**args):
    response = request('tools/call', dict(name='move_reminder', arguments=args))
    assert 'error' in response or response.get('result', {}).get('isError') or json.loads(response['result']['content'][0]['text']).get('success') is False, response

rid = None
try:
    tools = request('tools/list', {})['result']['tools']
    assert any(t['name'] == 'move_reminder' for t in tools)
    for args in ({}, {'list_name':''}, {'list_id':42}, {'list_id':'x','list_name':'y'}):
        rejected(reminder_id='missing', **args)
    rejected(reminder_id='missing', list_id='missing')
    lists = call('list_reminder_lists')['lists']
    # Use two distinct names since create_reminder and list_reminders accept names.
    unique = [l for l in lists if sum(x['name']==l['name'] for x in lists)==1]
    assert len(unique) >= 2, 'Need two lists with unique names for the live test'
    source, destination = unique[:2]
    title = 'MCP move integration test '+str(uuid.uuid4())
    rid = call('create_reminder', title=title, list_name=source['name'], notes='Preserve these notes', due_date='2030-01-15')['reminder_id']
    call('update_reminder', reminder_id=rid, priority='5')
    def find(list_name):
        return [r for r in call('list_reminders', list_name=list_name)['reminders'] if r['name']==title]
    before = find(source['name'])[0]
    rejected(reminder_id=rid, list_id='nonexistent-list-'+str(uuid.uuid4()))
    assert find(source['name'])[0] == before
    moved = call('move_reminder', reminder_id=rid, list_id=destination['id'])
    rid = moved['reminder_id']
    after = find(destination['name'])[0]
    assert not find(source['name'])
    for key in ['name','body','dueDate','priority','completed']:
        assert before.get(key) == after.get(key), key
    assert call('move_reminder', reminder_id=rid, list_id=destination['id'])['reminder_id'] == rid
    rid = call('move_reminder', reminder_id=rid, list_name=source['name'])['reminder_id']
    call('complete_reminder', reminder_id=rid)
    rid = call('move_reminder', reminder_id=rid, list_id=destination['id'])['reminder_id']
    completed = call('list_reminders', list_name=destination['name'], completed=True)['reminders']
    assert any(r['id']==rid and r['completed'] for r in completed)
    print('PASS: tool schema, invalid arguments, unknown IDs, move by ID/name, same-list move, preserved fields and completed reminder move')
finally:
    try:
        if rid:
            call('delete_reminder', reminder_id=rid)
            print('Temporary test reminder deleted')
    finally:
        if p:
            p.terminate()
            p.wait(timeout=10)

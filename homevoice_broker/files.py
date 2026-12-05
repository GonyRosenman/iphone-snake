"""Phone-reported selected-folder metadata. No content, filesystem or shell access.

Separate from native voice custody. Destructive requests only PROPOSE a named
file to the phone; the phone must obtain its own local confirmation and recheck
identity. Responses are phone reports, not independent device attestation.
"""
import asyncio
from copy import deepcopy
import math
import time
import uuid
from aiohttp import web


async def json_body(request):
    try: return await request.json()
    except (ValueError,UnicodeDecodeError): raise web.HTTPBadRequest(text='JSON object required')


class FileCatalog:
    def __init__(self):
        self.socket = None
        self.snapshot = None
        self.received_at = None
        self.operations = {}
        self.refresh_waiters = {}

    def _connected(self):
        return self.socket is not None and not self.socket.closed

    async def status(self, request):
        return web.json_response({'connected': self._connected(), 'hasSnapshot': self.snapshot is not None,
            'ageSeconds': None if self.received_at is None else round(time.monotonic()-self.received_at, 1),
            'entryCount': len(self.snapshot['entries']) if self.snapshot else 0,
            'partial': self.snapshot.get('partial') if self.snapshot else None}, headers={'Cache-Control':'no-store'})

    async def search(self, request):
        if not self.snapshot: raise web.HTTPConflict(text='Open Files in HomeVoice and connect a storage location first')
        query = request.query.get('q', '').casefold()
        if len(query) > 200: raise web.HTTPBadRequest(text='Query too long')
        kind = request.query.get('kind', 'file')
        if kind not in ('file','folder','all'): raise web.HTTPBadRequest(text='Invalid entry kind')
        try: limit = int(request.query.get('limit', '30'))
        except ValueError: raise web.HTTPBadRequest(text='Invalid limit')
        if not 1 <= limit <= 100: raise web.HTTPBadRequest(text='Limit must be 1..100')
        rows = [e for e in self.snapshot['entries'] if (kind == 'all' or e['kind'] == kind)
                and query in e['relativePath'].casefold()]
        rows.sort(key=lambda e: (-max(e['createdAt'],e['modifiedAt']), e['relativePath']))
        return web.json_response({'snapshotID':self.snapshot['snapshotID'], 'roots':self.snapshot['roots'],
            'connected':self._connected(), 'ageSeconds':round(time.monotonic()-self.received_at, 1),
            'partial':self.snapshot['partial'], 'unreadableCount':self.snapshot['unreadableCount'],
            'matches':len(rows), 'entries':rows[:limit], 'source':'paired phone report; metadata only'},
            headers={'Cache-Control':'no-store'})

    async def refresh(self, request):
        if await json_body(request) != {}: raise web.HTTPBadRequest(text='No paths or commands accepted')
        if not self._connected(): raise web.HTTPConflict(text='Open the Files screen on the phone')
        if self.refresh_waiters: raise web.HTTPConflict(text='A refresh is already pending')
        identifier = str(uuid.uuid4()); socket = self.socket
        future = asyncio.get_running_loop().create_future(); self.refresh_waiters[identifier] = future
        try:
            await socket.send_json({'type':'files.refresh','requestID':identifier})
            await asyncio.wait_for(asyncio.shield(future), 20)
            return web.json_response({'refreshed':True,'snapshotID':self.snapshot['snapshotID']})
        except (TimeoutError, ConnectionError): raise web.HTTPServiceUnavailable(text='Phone refresh not confirmed')
        finally: self.refresh_waiters.pop(identifier, None)

    async def propose_deletion(self, request):
        value = await json_body(request)
        if not isinstance(value, dict) or set(value) != {'snapshotID','entryID'}:
            raise web.HTTPBadRequest(text='Only an exact snapshot and entry are accepted')
        if not self._connected() or not self.snapshot: raise web.HTTPConflict(text='Phone Files connection required')
        if time.monotonic()-self.received_at > 300 or value['snapshotID'] != self.snapshot['snapshotID']:
            raise web.HTTPConflict(text='Refresh the phone inventory first')
        entry = next((e for e in self.snapshot['entries'] if e['id'] == value['entryID']), None)
        if not entry or entry['kind'] != 'file': raise web.HTTPConflict(text='Only a current individual file may be proposed')
        now = time.monotonic()
        for op in self.operations.values():
            if op['state'] == 'awaiting_phone_confirmation' and now > op['deadline']:
                op['state'] = 'expired'
        if any(op['state'] == 'awaiting_phone_confirmation' for op in self.operations.values()):
            raise web.HTTPConflict(text='A phone confirmation is already pending')
        # Bounded in-memory receipts; never evict a pending operation.
        if len(self.operations) >= 1000: raise web.HTTPServiceUnavailable(text='Operation receipt capacity reached')
        identifier = str(uuid.uuid4())
        self.operations[identifier] = {'state':'awaiting_phone_confirmation','deadline':now+60,
            'snapshotID':value['snapshotID'],'entryID':entry['id'],'socket':self.socket}
        try:
            await self.socket.send_json({'type':'files.proposeDeletion','requestID':identifier,
                'snapshotID':value['snapshotID'],'entryID':entry['id'],'expiresAt':time.time()+60})
        except ConnectionError:
            self.operations[identifier]['state'] = 'disconnected'
            raise web.HTTPServiceUnavailable(text='Phone disconnected before proposal')
        return web.json_response({'requestID':identifier,'state':'awaiting_phone_confirmation',
            'deleted':False}, status=202, headers={'Cache-Control':'no-store'})

    async def operation(self, request):
        op = self.operations.get(request.match_info['identifier'])
        if op is None: raise web.HTTPNotFound()
        if op['state'] == 'awaiting_phone_confirmation' and time.monotonic() > op['deadline']:
            op['state'] = 'expired'
        return web.json_response({k:op[k] for k in ('state','snapshotID','entryID')},
            headers={'Cache-Control':'no-store'})

    @staticmethod
    def validate_snapshot(value):
        if not isinstance(value, dict) or set(value) != {'snapshotID','roots','entries','partial','unreadableCount'}:
            raise ValueError('Unexpected inventory schema')
        uuid.UUID(value['snapshotID'])
        if (type(value['partial']) is not bool or type(value['unreadableCount']) is not int
                or not 0 <= value['unreadableCount'] <= 100000): raise ValueError('Invalid coverage')
        if not isinstance(value['roots'], list) or not 1 <= len(value['roots']) <= 16: raise ValueError('Invalid roots')
        roots = set()
        for root in value['roots']:
            if set(root) != {'id','name'} or not isinstance(root['name'], str) or not 1 <= len(root['name'].encode()) <= 1024:
                raise ValueError('Invalid root label')
            uuid.UUID(root['id'])
            if root['id'] in roots: raise ValueError('Duplicate root')
            roots.add(root['id'])
        if not isinstance(value['entries'], list) or len(value['entries']) > 1000: raise ValueError('Inventory limit exceeded')
        seen = set()
        for entry in value['entries']:
            if set(entry) != {'id','rootID','relativePath','kind','byteCount','modifiedAt','createdAt'}: raise ValueError('Unexpected metadata')
            uuid.UUID(entry['id'])
            path = entry['relativePath']
            if (entry['id'] in seen or entry['rootID'] not in roots or entry['kind'] not in ('file','folder')
                    or not isinstance(path, str) or not 1 <= len(path.encode()) <= 1024
                    or path.startswith('/') or any(p in ('','.','..') for p in path.split('/'))
                    or any(ord(c)<32 for c in path)
                    or type(entry['byteCount']) is not int or not 0 <= entry['byteCount'] <= 2**63-1
                    or type(entry['modifiedAt']) not in (int,float) or not math.isfinite(entry['modifiedAt'])
                    or entry['modifiedAt'] < 0
                    or type(entry['createdAt']) not in (int,float) or not math.isfinite(entry['createdAt'])
                    or entry['createdAt'] < 0): raise ValueError('Invalid file metadata')
            seen.add(entry['id'])
        return deepcopy(value)

    async def events(self, request):
        if self._connected(): raise web.HTTPConflict(text='A phone Files connection is already active')
        ws = web.WebSocketResponse(heartbeat=10, max_msg_size=2*1024*1024)
        # Reserve before prepare awaits, so concurrent connects cannot both win.
        self.socket = ws; self.snapshot = None; self.received_at = None
        try:
            await ws.prepare(request)
            await ws.send_json({'type':'files.connected'})
            async for message in ws:
                if message.type != web.WSMsgType.TEXT: continue
                try:
                    data = message.json()
                    if data.get('type') == 'files.snapshot' and set(data) == {'type','snapshot','requestID'}:
                        snapshot = self.validate_snapshot(data['snapshot'])
                        request_id = data['requestID']
                        if request_id is not None: uuid.UUID(request_id)
                        # Late metadata may refresh this phone's index, but cannot
                        # fulfill a different operation or trigger any mutation.
                        self.snapshot = snapshot; self.received_at = time.monotonic()
                        await ws.send_json({'type':'files.indexed','snapshotID':snapshot['snapshotID']})
                        waiter = self.refresh_waiters.get(request_id)
                        if waiter is not None and not waiter.done(): waiter.set_result(True)
                    elif data.get('type') == 'files.refreshFailed' and set(data) == {'type','requestID','code'}:
                        waiter = self.refresh_waiters.get(data['requestID'])
                        if waiter is None or data['code'] not in ('busy','access'): raise ValueError('Unknown refresh failure')
                        if not waiter.done(): waiter.set_exception(ConnectionError('Phone refresh refused'))
                    elif data.get('type') == 'files.decision' and set(data) == {'type','requestID','state'}:
                        op = self.operations.get(data['requestID'])
                        if (op is None or op['socket'] is not ws or op['state'] != 'awaiting_phone_confirmation'
                                or time.monotonic() > op['deadline']
                                or data['state'] not in ('deleted','cancelled','changed','failed','expired')):
                            raise ValueError('Unexpected decision')
                        op['state'] = data['state']
                    else: raise ValueError('Unsupported file event')
                except (ValueError, TypeError, KeyError, AttributeError):
                    await ws.close(code=1008, message=b'Invalid file metadata/control event')
        finally:
            if self.socket is ws:
                self.socket = None; self.snapshot = None; self.received_at = None
                for op in self.operations.values():
                    if op['socket'] is ws and op['state'] == 'awaiting_phone_confirmation': op['state']='disconnected'
                for waiter in self.refresh_waiters.values():
                    if not waiter.done(): waiter.set_exception(ConnectionError('Phone disconnected'))
        return ws

    async def shutdown(self, app):
        if self.socket is not None: await self.socket.close(code=1001)


def install_file_routes(app):
    catalog = FileCatalog()
    app[web.AppKey('files', FileCatalog)] = catalog
    app.router.add_get('/v1/files/status', catalog.status)
    app.router.add_get('/v1/files/search', catalog.search)
    app.router.add_post('/v1/files/refresh', catalog.refresh)
    app.router.add_post('/v1/files/propose-deletion', catalog.propose_deletion)
    app.router.add_get('/v1/files/operations/{identifier}', catalog.operation)
    app.router.add_get('/v1/files/events', catalog.events)
    app.on_shutdown.append(catalog.shutdown)

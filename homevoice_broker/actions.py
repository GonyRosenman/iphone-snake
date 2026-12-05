"""Opt-in typed proposals, never a remote shell or an iOS wake mechanism.

Queue/receipts live only in this process (maximum 64; ten minute expiry).
Claim is one-way: a lost response or uncertain phone save is never replayed.
No EventKit contents, calendar IDs or access tokens are accepted here.
"""
import math
import time
import uuid
import unicodedata
from aiohttp import web
from .server import body


class ReminderQueue:
    def __init__(self, clock=time.time):
        self.clock = clock
        self.items = {}

    def expire(self):
        for item in self.items.values():
            if item['state'] == 'pending' and item['proposal']['expiresAt'] <= self.clock():
                item['state'] = 'expired'

    async def create(self, request):
        data = await body(request)
        if set(data) != {'id', 'title', 'dueAt'}:
            raise web.HTTPBadRequest(text='Only id, title and dueAt are supported')
        try:
            identifier = str(uuid.UUID(data['id']))
        except (ValueError, TypeError, AttributeError):
            raise web.HTTPBadRequest(text='Invalid proposal identity')
        title, due = data['title'], data['dueAt']
        if (not isinstance(title, str) or not 1 <= len(title.strip()) <= 160
                or any(unicodedata.category(c) in ('Cc', 'Cf', 'Cs') for c in title)):
            raise web.HTTPBadRequest(text='A short, single-line title is required')
        if due is not None and (type(due) not in (int, float) or not math.isfinite(due)
                               or not self.clock() < due <= self.clock() + 366 * 86400):
            raise web.HTTPBadRequest(text='Due time must be within the next year')
        if identifier in self.items:
            raise web.HTTPConflict(text='Identity already used; inspect receipt, never resubmit')
        self.expire()
        # No eviction of used identities: process restart is an explicit queue reset.
        if len(self.items) >= 64:
            raise web.HTTPServiceUnavailable(text='Queue full; inspect existing operations')
        proposal = {'id': identifier, 'title': title.strip(), 'dueAt': due,
                    'expiresAt': self.clock() + 600}
        self.items[identifier] = {'proposal': proposal, 'state': 'pending', 'claim': None}
        return web.json_response({'proposal': proposal, 'state': 'pending', 'saved': False}, status=202)

    async def next(self, request):
        self.expire()
        value = next((x['proposal'] for x in self.items.values() if x['state'] == 'pending'), None)
        return web.json_response({'proposal': value}, headers={'Cache-Control': 'no-store'})

    def item(self, request):
        self.expire()
        item = self.items.get(request.match_info['id'])
        if item is None:
            raise web.HTTPNotFound(text='Unknown proposal (queue may have restarted)')
        return item

    async def status(self, request):
        item = self.item(request)
        return web.json_response({'proposal': item['proposal'], 'state': item['state'],
            'saved': item['state'] == 'phone_reported_saved'}, headers={'Cache-Control': 'no-store'})

    async def claim(self, request):
        data = await body(request)
        if data != {'confirmed': True} or type(data.get('confirmed')) is not bool:
            raise web.HTTPBadRequest(text='Exact local confirmation required')
        item = self.item(request)
        if item['state'] != 'pending':
            raise web.HTTPConflict(text='Expired or already claimed; no replay')
        # No await between state check and spend; two UI/Intent clients cannot both claim.
        item['state'] = 'claimed'
        item['claim'] = str(uuid.uuid4())
        return web.json_response({'proposal': item['proposal'], 'claim': item['claim']},
                                 headers={'Cache-Control': 'no-store'})

    async def receipt(self, request):
        data = await body(request)
        if set(data) != {'claim', 'state'} or data.get('state') not in ('saved', 'uncertain'):
            raise web.HTTPBadRequest(text='Only a bounded phone outcome is supported')
        item = self.item(request)
        expected = 'phone_reported_' + data['state']
        if item['claim'] is None or data.get('claim') != item['claim']:
            raise web.HTTPConflict(text='Claim mismatch')
        if item['state'] not in ('claimed', expected):
            raise web.HTTPConflict(text='Conflicting receipt')
        item['state'] = expected
        return web.json_response({'state': expected})


def install_action_routes(app, *, clock=time.time):
    queue = ReminderQueue(clock)
    app.router.add_post('/v1/actions/reminders', queue.create)
    app.router.add_get('/v1/actions/reminders/next', queue.next)
    app.router.add_get('/v1/actions/reminders/{id}', queue.status)
    app.router.add_post('/v1/actions/reminders/{id}/claim', queue.claim)
    app.router.add_post('/v1/actions/reminders/{id}/receipt', queue.receipt)

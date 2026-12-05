"""Real HTTP queue/claim/receipt protocol; no real Reminders or native voice.

Mutations: accept commands/unauth requests, change/replay a displayed proposal,
double-claim from UI+Siri, expire a claimed outcome, or report enqueue as save.
"""
import asyncio
import unittest
import uuid
from aiohttp.test_utils import TestClient, TestServer
from homevoice_broker.server import create_app
from homevoice_broker.native import ManagedNativeHost

SECRET = 'actions-test-fixture-not-a-real-pairing-secret'

class ReminderTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.native_calls = 0
        def forbidden():
            self.native_calls += 1
            raise AssertionError('Actions cannot create native voice')
        self.host = ManagedNativeHost({'enabled': False, 'actions_enabled': True}, runtime_factory=forbidden)
        self.client = TestClient(TestServer(create_app(SECRET, self.host)))
        await self.client.start_server()
        self.headers = {'Authorization': 'Bearer ' + SECRET}
    async def asyncTearDown(self):
        await self.client.close()
        self.assertEqual(self.native_calls, 0)
        self.assertIsNone(self.host.rpc)
        self.assertIsNone(self.host.slot)
    async def post(self, path, data):
        return await self.client.post('/v1/actions/reminders' + path, json=data, headers=self.headers)
    async def proposal(self, **changes):
        body = {'id': str(uuid.uuid4()), 'title': 'Fixture reminder', 'dueAt': None}
        body.update(changes)
        response = await self.post('', body)
        self.assertEqual(response.status, 202)
        value = await response.json()
        self.assertFalse(value['saved'])
        return value['proposal']
    async def test_auth_origin_and_opt_in_independent_of_voice(self):
        for headers in ({}, {'Authorization': 'Bearer wrong'}, dict(self.headers, Origin='https://foreign.example')):
            self.assertEqual((await self.client.get('/v1/actions/reminders/next', headers=headers)).status, 401)
            self.assertEqual((await self.client.post('/v1/actions/reminders', json={}, headers=headers)).status, 401)
        client = TestClient(TestServer(create_app(SECRET, ManagedNativeHost({'enabled': False}))))
        await client.start_server()
        try:
            self.assertEqual((await client.get('/v1/actions/reminders/next', headers=self.headers)).status, 404)
        finally: await client.close()
        ws = await self.client.ws_connect('/v1/events', headers=self.headers)
        control = (await ws.receive_json())['connectionID']
        try:
            response = await self.client.post('/v1/calls', json={'callID': str(uuid.uuid4()), 'sdp': 'v=0', 'controlID': control}, headers=self.headers)
            self.assertEqual(response.status, 503)
        finally: await ws.close()
    async def test_typed_payload_no_commands_and_no_existing_reminder_data(self):
        for data in ({'command': 'anything'}, {'id': 'bad', 'title': 'A', 'dueAt': None},
                     {'id': str(uuid.uuid4()), 'title': 'A\nB', 'dueAt': None},
                     {'id': str(uuid.uuid4()), 'title': 'A', 'dueAt': True},
                     {'id': str(uuid.uuid4()), 'title': 'A', 'dueAt': float('nan')}):
            self.assertEqual((await self.post('', data)).status, 400)
        self.assertEqual((await self.client.post('/v1/actions/reminders', data='bad-json', headers=self.headers)).status, 400)
        p = await self.proposal(title='תזכורת לדוגמה')
        response = await self.client.get('/v1/actions/reminders/next', headers=self.headers)
        self.assertEqual((await response.json())['proposal'], p)
        self.assertEqual((await self.post('/'+p['id']+'/claim', {'confirmed': 1})).status, 400)
    async def test_one_claim_across_ui_and_intent_and_exact_receipt(self):
        p = await self.proposal()
        path = '/' + p['id']
        responses = await asyncio.gather(self.post(path+'/claim', {'confirmed': True}), self.post(path+'/claim', {'confirmed': True}))
        self.assertEqual(sorted(r.status for r in responses), [200, 409])
        claim = await next(r for r in responses if r.status == 200).json()
        self.assertEqual(claim['proposal'], p)
        response = await self.client.get('/v1/actions/reminders'+path, headers=self.headers)
        self.assertEqual((await response.json())['state'], 'claimed')
        self.assertEqual((await self.post(path+'/receipt', {'claim': str(uuid.uuid4()), 'state': 'saved'})).status, 409)
        self.assertEqual((await self.post(path+'/receipt', {'claim': claim['claim'], 'state': 'saved'})).status, 200)
        self.assertEqual((await self.post(path+'/receipt', {'claim': claim['claim'], 'state': 'saved'})).status, 200)
        self.assertEqual((await self.post(path+'/receipt', {'claim': claim['claim'], 'state': 'uncertain'})).status, 409)
        response = await self.client.get('/v1/actions/reminders'+path, headers=self.headers)
        self.assertEqual((await response.json())['state'], 'phone_reported_saved')
        self.assertEqual((await self.post('', {'id': p['id'].upper(), 'title': 'Replacement', 'dueAt': None})).status, 409)
    async def test_stale_confirmation_does_not_consume_replacement(self):
        # Inject clock only at route installation; real HTTP/production state transitions.
        from homevoice_broker.actions import install_action_routes
        from aiohttp import web
        now = [1000000.0]
        app = web.Application()
        install_action_routes(app, clock=lambda: now[0])
        client = TestClient(TestServer(app)); await client.start_server()
        try:
            async def create(title):
                response = await client.post('/v1/actions/reminders', json={'id': str(uuid.uuid4()), 'title': title, 'dueAt': None})
                return (await response.json())['proposal']
            a = await create('A')
            now[0] += 601
            b = await create('B')
            response = await client.post('/v1/actions/reminders/'+a['id']+'/claim', json={'confirmed': True})
            self.assertEqual(response.status, 409)
            response = await client.get('/v1/actions/reminders/next')
            self.assertEqual((await response.json())['proposal'], b)
            response = await client.post('/v1/actions/reminders/'+b['id']+'/claim', json={'confirmed': True})
            claim = (await response.json())['claim']
            now[0] += 601
            response = await client.post('/v1/actions/reminders/'+b['id']+'/receipt', json={'claim': claim, 'state': 'uncertain'})
            self.assertEqual(response.status, 200)
            response = await client.post('/v1/actions/reminders/'+b['id']+'/claim', json={'confirmed': True})
            self.assertEqual(response.status, 409)
        finally: await client.close()

    async def test_real_home_connector_only_proposes_and_reads_receipt(self):
        import json
        import sys
        import tempfile
        from pathlib import Path
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            secret = root/'pairing'; secret.write_text(SECRET); secret.chmod(0o600)
            config = root/'connector.json'
            config.write_text(json.dumps({'home_origin': str(self.client.make_url('')).rstrip('/'), 'pairing_secret_file': str(secret)}))
            config.chmod(0o600)
            identifier = str(uuid.uuid4())
            async def cli(*args):
                process = await asyncio.create_subprocess_exec(sys.executable, 'scripts/phone-reminders.py', '--config', str(config), *args,
                    stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
                output, error = await process.communicate()
                self.assertEqual(process.returncode, 0, error.decode())
                return json.loads(output)
            queued = await cli('--id', identifier, '--title', 'CLI fixture')
            self.assertFalse(queued['saved'])
            receipt = await cli('--operation', identifier)
            self.assertEqual(receipt['state'], 'pending')
            self.assertFalse(receipt['saved'])

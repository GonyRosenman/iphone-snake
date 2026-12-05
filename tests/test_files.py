"""Real authenticated HTTP and paired-phone protocol, no device or user files.

Mutations: bypass auth, accept a path/content payload, let Files authorize voice,
report proposal as deletion, replay/foreign decisions, or retain revoked metadata.
The phone peer here reports fixture metadata; this does not prove a real iPhone.
"""
import asyncio
import unittest
import uuid
from aiohttp import WSMsgType
from aiohttp.test_utils import TestClient, TestServer
from homevoice_broker.server import create_app
from homevoice_broker.native import ManagedNativeHost

SECRET='files-protocol-fixture-not-an-actual-device-secret'
def identifier(): return str(uuid.uuid4())

class PhoneFileTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.runtime_calls=0
        def forbidden():
            self.runtime_calls+=1;raise AssertionError('No native runtime for file operations')
        self.host=ManagedNativeHost({'enabled':False,'files_enabled':True}, runtime_factory=forbidden)
        self.client=TestClient(TestServer(create_app(SECRET,self.host)))
        await self.client.start_server()
        self.headers={'Authorization':'Bearer '+SECRET}
        self.ws=None
        root=identifier()
        self.snapshot={'snapshotID':identifier(),'roots':[{'id':root,'name':'Fixture Downloads'}],
            'entries':[{'id':identifier(),'rootID':root,'relativePath':'folder/new.torrent','kind':'file','byteCount':42,'modifiedAt':20,'createdAt':30},
                       {'id':identifier(),'rootID':root,'relativePath':'folder','kind':'folder','byteCount':0,'modifiedAt':10,'createdAt':5}],
            'partial':True,'unreadableCount':1}
    async def asyncTearDown(self):
        if self.ws: await self.ws.close()
        await self.client.close()
        self.assertEqual(self.runtime_calls,0)
        self.assertIsNone(self.host.rpc);self.assertIsNone(self.host.slot)
    async def phone(self):
        self.ws=await self.client.ws_connect('/v1/files/events',headers=self.headers)
        self.assertEqual((await self.ws.receive_json())['type'],'files.connected')
        await self.index()
    async def index(self, requestID=None):
        await self.ws.send_json({'type':'files.snapshot','snapshot':self.snapshot,'requestID':requestID})
        self.assertEqual(await self.ws.receive_json(),{'type':'files.indexed','snapshotID':self.snapshot['snapshotID']})
    async def proposal(self):
        response=await self.client.post('/v1/files/propose-deletion',json={'snapshotID':self.snapshot['snapshotID'],
            'entryID':self.snapshot['entries'][0]['id']},headers=self.headers)
        return response
    async def test_auth_and_origin_cover_metadata_and_proposals(self):
        for headers in ({},{'Authorization':'Bearer incorrect'},dict(self.headers,Origin='https://untrusted.example')):
            for path in ('/v1/files/status','/v1/files/search'):
                self.assertEqual((await self.client.get(path,headers=headers)).status,401)
            self.assertEqual((await self.client.post('/v1/files/propose-deletion',json={},headers=headers)).status,401)
    async def test_file_search_is_metadata_only_and_does_not_admit_voice(self):
        await self.phone()
        response=await self.client.get('/v1/files/search?q=TORRENT',headers=self.headers)
        value=await response.json();self.assertEqual(response.status,200)
        self.assertEqual(value['entries'],self.snapshot['entries'][:1]);self.assertTrue(value['partial'])
        self.assertEqual(value['unreadableCount'],1);self.assertEqual(value['roots'],self.snapshot['roots'])
        response=await self.client.post('/v1/calls',json={'callID':identifier(),'sdp':'v=0','controlID':identifier()},headers=self.headers)
        self.assertEqual(response.status,409)
    async def test_proposal_waits_for_phone_decision_and_blocks_overlap(self):
        await self.phone();response=await self.proposal();self.assertEqual(response.status,202)
        proposal=await response.json();self.assertFalse(proposal['deleted'])
        event=await self.ws.receive_json();self.assertEqual(event['type'],'files.proposeDeletion')
        self.assertEqual(event['entryID'],self.snapshot['entries'][0]['id'])
        self.assertNotIn('relativePath',event);self.assertNotIn('path',event)
        self.assertEqual((await self.proposal()).status,409)
        response=await self.client.get('/v1/files/operations/'+proposal['requestID'],headers=self.headers)
        self.assertEqual((await response.json())['state'],'awaiting_phone_confirmation')
        await self.ws.send_json({'type':'files.decision','requestID':proposal['requestID'],'state':'cancelled'})
        # A subsequent same-socket index acknowledgement orders the decision.
        await self.index()
        response=await self.client.get('/v1/files/operations/'+proposal['requestID'],headers=self.headers)
        self.assertEqual((await response.json())['state'],'cancelled')
    async def test_only_current_individual_file_ids_can_be_proposed(self):
        await self.phone()
        for body in ({'snapshotID':identifier(),'entryID':self.snapshot['entries'][0]['id']},
                     {'snapshotID':self.snapshot['snapshotID'],'entryID':identifier()},
                     {'snapshotID':self.snapshot['snapshotID'],'entryID':self.snapshot['entries'][1]['id']}):
            self.assertEqual((await self.client.post('/v1/files/propose-deletion',json=body,headers=self.headers)).status,409)
        for path in ('/v1/files/refresh','/v1/files/propose-deletion'):
            self.assertEqual((await self.client.post(path,json={'path':'/outside','command':'delete'},headers=self.headers)).status,400)
    async def test_refresh_crosses_real_control_connection(self):
        await self.phone()
        request=asyncio.create_task(self.client.post('/v1/files/refresh',json={},headers=self.headers))
        event=await self.ws.receive_json();self.assertEqual(event['type'],'files.refresh')
        self.snapshot['snapshotID']=identifier()
        await self.index(event['requestID'])
        response=await request;self.assertEqual(response.status,200)
        self.assertEqual((await response.json())['snapshotID'],self.snapshot['snapshotID'])
    async def test_disconnect_revokes_pending_proposal_and_clears_inventory(self):
        await self.phone();proposal=await (await self.proposal()).json();await self.ws.receive_json()
        await self.ws.close()
        response=await self.client.get('/v1/files/search',headers=self.headers);self.assertEqual(response.status,409)
        response=await self.client.get('/v1/files/operations/'+proposal['requestID'],headers=self.headers)
        self.assertEqual((await response.json())['state'],'disconnected')
    async def test_unsupported_content_or_escape_path_closes_file_channel(self):
        await self.phone()
        self.snapshot['entries'][0]['relativePath']='../outside'
        await self.ws.send_json({'type':'files.snapshot','snapshot':self.snapshot,'requestID':None})
        self.assertEqual((await self.ws.receive()).type,WSMsgType.CLOSE)
        self.assertEqual((await self.client.get('/v1/files/search',headers=self.headers)).status,409)
    async def test_foreign_or_replayed_phone_decision_is_not_a_delete_receipt(self):
        await self.phone()
        await self.ws.send_json({'type':'files.decision','requestID':identifier(),'state':'deleted'})
        self.assertEqual((await self.ws.receive()).type,WSMsgType.CLOSE)
        self.assertEqual((await self.client.get('/v1/files/search',headers=self.headers)).status,409)

    async def test_invalid_json_is_a_client_error(self):
        for path in ('/v1/files/refresh','/v1/files/propose-deletion'):
            response=await self.client.post(path,data='{broken',headers=self.headers|{'Content-Type':'application/json'})
            self.assertEqual(response.status,400)

    async def test_status_only_configuration_does_not_enable_file_routes(self):
        async with TestClient(TestServer(create_app(SECRET,ManagedNativeHost({'enabled':False})))) as client:
            self.assertEqual((await client.get('/v1/files/status',headers=self.headers)).status,404)

    async def test_real_home_agent_cli_reads_only_paired_metadata(self):
        import tempfile,json,sys
        from pathlib import Path
        await self.phone()
        with tempfile.TemporaryDirectory() as directory:
            root=Path(directory);secret=root/'secret';secret.write_text(SECRET);secret.chmod(0o600)
            config=root/'connector.json';config.write_text(json.dumps({'home_origin':str(self.client.make_url('/')).rstrip('/'),'pairing_secret_file':str(secret)}));config.chmod(0o600)
            process=await asyncio.create_subprocess_exec(sys.executable,'scripts/phone-files.py','--config',str(config),'--query','torrent',stdout=asyncio.subprocess.PIPE,stderr=asyncio.subprocess.PIPE)
            output,error=await process.communicate()
            self.assertEqual(process.returncode,0,error.decode())
            self.assertEqual(json.loads(output)['entries'],self.snapshot['entries'][:1])

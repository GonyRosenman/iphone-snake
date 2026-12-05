"""Query the paired phone's metadata; never reads content or directly deletes.

The phone must be running the reviewed Files-capable app and grant a location.
The secret is read from a local private file, never an argument value or URL.
"""
import argparse
import json
from pathlib import Path
import urllib.error
import urllib.parse
import urllib.request


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config', type=Path, required=True, help='Trusted local private connector configuration')
    parser.add_argument('--query', default='')
    parser.add_argument('--kind', choices=['file','folder','all'], default='file')
    parser.add_argument('--refresh', action='store_true')
    parser.add_argument('--propose-deletion', nargs=2, metavar=('SNAPSHOT_ID','ENTRY_ID'))
    parser.add_argument('--operation', help='Read a prior phone-confirmation receipt')
    args = parser.parse_args()
    if not args.config.is_file() or args.config.is_symlink() or args.config.stat().st_mode & 0o077: parser.error('Connector config must be a private regular file')
    config=json.loads(args.config.read_text())
    if set(config) != {'home_origin','pairing_secret_file'}: parser.error('Unexpected connector config')
    home=config['home_origin'];secret_file=Path(config['pairing_secret_file'])
    origin = urllib.parse.urlsplit(home)
    private_transport = origin.scheme == 'https' or (origin.scheme == 'http' and origin.hostname in ('localhost','127.0.0.1','::1'))
    if (not private_transport or not origin.hostname or origin.username or origin.password
            or origin.query or origin.fragment or origin.path not in ('','/')): parser.error('Use the approved private HTTPS origin or a loopback-only HTTP origin')
    if not secret_file.is_file() or secret_file.is_symlink() or secret_file.stat().st_mode & 0o077: parser.error('Secret file must be private')
    secret = secret_file.read_text().strip()
    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, req, fp, code, msg, headers, newurl): return None
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
    def request(path, body=None):
        headers = {'Authorization':'Bearer '+secret}
        data = None
        if body is not None: data=json.dumps(body).encode();headers['Content-Type']='application/json'
        with opener.open(urllib.request.Request(home.rstrip('/')+path, data=data,headers=headers),timeout=25) as response:
            return json.load(response)
    try:
        if args.propose_deletion:
            result=request('/v1/files/propose-deletion',dict(zip(('snapshotID','entryID'),args.propose_deletion)))
        elif args.operation:
            import uuid
            uuid.UUID(args.operation)
            result=request('/v1/files/operations/'+urllib.parse.quote(args.operation,safe=''))
        else:
            if args.refresh: request('/v1/files/refresh',{})
            result=request('/v1/files/search?'+urllib.parse.urlencode({'q':args.query,'kind':args.kind}))
        print(json.dumps(result,ensure_ascii=False,indent=2))
    except urllib.error.HTTPError as error:
        print(json.dumps({'http':error.code,'message':error.read(300).decode(errors='replace')}));return 1
    except Exception as error:
        print(json.dumps({'error_type':type(error).__name__}));return 1
    return 0

if __name__ == '__main__': raise SystemExit(main())

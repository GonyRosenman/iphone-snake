"""Private paired connector transport: no redirects, env proxy or token arguments."""
import json
from pathlib import Path
import urllib.parse
import urllib.request

def connector(config_path, parser):
    if not config_path.is_file() or config_path.is_symlink() or config_path.stat().st_mode & 0o077: parser.error('Connector config must be a private regular file')
    config=json.loads(config_path.read_text())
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
    return request

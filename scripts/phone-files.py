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
    from phone_connector import connector
    request = connector(args.config, parser)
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

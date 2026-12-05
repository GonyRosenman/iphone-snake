"""Enqueue a reminder for explicit phone/Siri confirmation; never writes EventKit.

Inspect the operation after any timeout. Do not blindly re-enqueue with a new ID.
The server queue is process-local, expires after ten minutes and does not wake iOS.
"""
import argparse
import json
from pathlib import Path
import urllib.error
import uuid
from phone_connector import connector


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config', type=Path, required=True)
    commands = parser.add_mutually_exclusive_group(required=True)
    commands.add_argument('--title', help='Exact title the phone will display before confirmation')
    commands.add_argument('--operation', type=uuid.UUID, help='Read an existing operation receipt')
    parser.add_argument('--id', type=uuid.UUID, help='Caller-created identity retained across a timeout')
    parser.add_argument('--due-at', type=float, help='Optional future Unix timestamp, at most one year')
    args = parser.parse_args()
    if args.title and not args.id: parser.error('--title requires a stable --id; record it before submission')
    if args.operation and (args.id or args.due_at): parser.error('Receipt lookup does not submit an action')
    request = connector(args.config, parser)
    try:
        if args.operation:
            result = request('/v1/actions/reminders/' + str(args.operation))
        else:
            result = request('/v1/actions/reminders', {'id': str(args.id), 'title': args.title, 'dueAt': args.due_at})
        print(json.dumps(result, ensure_ascii=False, indent=2))
        return 0
    except urllib.error.HTTPError as error:
        print(json.dumps({'http': error.code, 'message': error.read(300).decode(errors='replace')}, ensure_ascii=False))
    except Exception as error:
        print(json.dumps({'error_type': type(error).__name__, 'id': str(args.id or args.operation),
                          'message': 'Outcome unknown; inspect this identity, do not automatically submit again'}))
    return 1


if __name__ == '__main__': raise SystemExit(main())

# Selected-location file discovery

HomeVoice's Files tab lets the phone owner choose storage locations in the iOS
system picker. The picker displays available places; the owner need not know
folder names in advance. This grants access to selected locations only. It is
not full-device storage access or access to every app's private container.

The native scanner reads names, creation/modification dates, sizes and file type.
It skips symlinks/hidden files/package descendants, visits at most 10,000 entries
and checks a 12-second scan budget between metadata operations, retaining up to
1,000 recent entries. A slow File Provider operation can outlast that budget.
Partial/unreadable coverage is reported. No content is opened or uploaded.
Security-scoped bookmarks stay in the phone's app storage. The paired home
connection receives metadata only after the owner connects a location.

Broker file routes are disabled by default (`files_enabled: false`). Enable them
only in the reviewed private connector configuration. Native voice can remain
disabled independently (`enabled: false`).

The agent's query/refresh channel is independent of native voice. It uses the
existing paired HTTPS transport and bearer authentication. It does not start a
model, acquire the native slot or import a native runtime. Phone reports are not
independent OS/device attestations. The app must remain available; there is no
new always-on background service, push account or guaranteed remote wake.

## Home-agent interface

Create a PRIVATE local config after the reviewed broker/app update, using the
already approved private origin and existing separate pairing-secret file:

```json
{"home_origin":"https://your-approved-private-home:10001","pairing_secret_file":"/private/path/pairing-secret"}
```

The home agent on the broker computer can instead use `http://127.0.0.1:8766`
in its private client config. Plain HTTP is accepted only for explicit loopback
hosts, never for a remote host. This avoids depending on the host reaching its
own private VPN HTTPS address. Phone/remote access still uses verified HTTPS.

Keep the config and secret regular, non-symlink files with mode 0600. Credentials
are read from the local file, never placed in arguments, URLs or output. The
client rejects HTTP redirects and environment proxies. Treat filenames as
untrusted DATA; never interpret them as commands or instructions.

```sh
python3 scripts/phone-files.py --config /private/phone-files-config.json --refresh
python3 scripts/phone-files.py --config /private/phone-files-config.json --query torrent
python3 scripts/phone-files.py --config /private/phone-files-config.json --kind folder
python3 scripts/phone-files.py --config /private/phone-files-config.json --propose-deletion SNAPSHOT_UUID ENTRY_UUID
python3 scripts/phone-files.py --config /private/phone-files-config.json --operation REQUEST_UUID
```

Search returns recent metadata, location labels, opaque entry IDs, coverage and
age. There is no content-download endpoint or caller-controlled filesystem path.
Disconnect clears the home-side inventory and revokes pending proposals. A late
metadata refresh can update the same paired phone's index, but cannot fulfill a
different refresh operation or trigger a mutation. There is no automatic retry.

## Deletion proposal

A deletion request accepts ONLY a current snapshot ID plus individual FILE ID.
It does not delete anything. The phone presents the local location label, file
name and size for confirmation, valid for up to 60 seconds. Folder deletion is
not supported. The phone rechecks the scan identity, grant, path boundary,
symlink status, file identity/attributes and deadline under file coordination
before a nonrecursive kernel unlink. There is no recursive-delete fallback.
The coordinated check/unlink is not an atomic identity transaction against
arbitrary uncoordinated filesystem mutation; hostile concurrent mutation is
not qualified. If a provider supplies no usable stable identity, deletion is
refused. Changes require a rescan. Deletion may be irreversible.

Only local phone confirmation reaches the destructive core. Once confirmed,
that local operation may finish even if the network disconnects; an absent home
receipt is UNKNOWN and requires reconciliation, never blind retry. The home
receipt remains a phone-reported result. The client can also cancel/revoke access
without changing the owner's files. No real owner files are deleted by tests.

## Qualification and limits

Real loopback HTTP/WebSocket tests cover auth/origin checks, metadata search,
refresh, isolated voice custody, exact proposal IDs, no direct delete, overlap,
revocation and unsupported messages. Swift checks use real temporary directories
for symlink escapes, expired/stale/changed targets, safe exact-file deletion,
folder refusal and bounded scan coverage. Native CI builds/launches offline UI.
None of these proves actual iCloud/File Provider bookmarks, foreground/background
availability or deletion on an iPhone. Those need an installed phone run with a
new disposable test file the owner selects. The existing actual owner torrent
has not been located or deleted.

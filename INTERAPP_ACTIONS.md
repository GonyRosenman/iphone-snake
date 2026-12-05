# Actions across iPhone apps

HomeVoice 1.3 adds a concrete first adapter: a home agent proposes a reminder,
the owner reviews its exact title/time, and the phone creates it with EventKit.
It exposes the same review through an App Intent in Shortcuts/Siri. The main
HomeVoice UI and Apple's Reminders UI do not need to open for that intent.

This is source/build functionality. A successful build, offline preview or fake
phone protocol test is **not** proof of EventKit permission, a real reminder,
Siri discovery, execution while another app is foreground, or phone reliability.
Those require installation and an explicit owner-run qualification.

## What runs concurrently

| Route | While using another app | Current boundary |
| --- | --- | --- |
| Home computer + supported cloud service API | Computer work can continue independently; the phone app later syncs | Each service needs its own authorized account/action. No arbitrary private service writes were made here. |
| HomeVoice Reminders App Intent | User invokes a bounded action through Siri/Shortcuts; the system may display confirmation/authentication | Implemented with iOS 16-compatible APIs. Does not remotely wake iOS. |
| Background refresh/processing | iOS chooses when ordinary scheduled work runs | Not an always-on agent; not used by this adapter. |
| iOS 26 continued processing | User-started work may continue after leaving an app, with visible progress/cancel | Investigated, not implemented; current build uses Xcode 16.4. |
| Screen/touch automation | Uses the same foreground screen the person uses | Not suitable for independent work behind another app. |

App Intents expose capabilities declared by an app. They do not confer access to
every other app's private data or silently invoke arbitrary third-party intents.
Opening a `shortcuts://` URL opens Shortcuts; it is not a remote background worker.
No dedicated automation phone, third-party automation subscription, new push
service, private API or jailbreak is part of this implementation.

## Reminder contract

The broker adds routes only when `actions_enabled` is explicitly `true`.
This flag is independent of `enabled` (native voice) and `files_enabled`.
It defaults off, including in existing installations until explicitly deployed.
The existing pairing authentication/origin rejection covers every route.

1. The home agent creates a stable UUID **before** submission, then posts
   `{id, title, dueAt}` to `/v1/actions/reminders`. `dueAt` is null or a future
   Unix timestamp within a year. Only this action type is accepted.
2. A `202/pending/saved:false` response means queued, not saved. Maximum 64
   identities per broker lifetime; pending items expire after ten minutes.
   Queue/receipts are in memory. A broker restart loses them and is not a retry.
3. After one-time local opt-in + iOS Reminders permission, the owner fetches a
   proposal in Actions, or invokes “אישור תזכורת מהבית” in Shortcuts/Siri.
   The exact immutable proposal and saved pairing connection survive confirmation.
4. Only after explicit confirmation, the phone claims that identity once.
   Concurrent UI/Intent claims cannot both succeed. The phone rechecks pairing,
   permission, expiry and response identity before writing.
5. The phone exclusively writes and synchronizes a local spent-identity file
   before one EventKit commit. It never automatically retries an uncertain save.
   These files are app-local and retained across ordinary app restarts. This is
   not a physical power-loss or uninstall/reinstall durability qualification.
6. Save goes to the phone's writable default Reminders list. Existing reminders,
   list contents and calendar identifiers are not scanned or uploaded. The OS
   requires **full** Reminders access; HomeVoice explains that scope before opt-in.
7. `phone_reported_saved` is a paired client's report, not independent device
   attestation. Lost claim replies or interrupted writes remain claimed/uncertain.
   Check Reminders manually before creating any replacement request.

The phone's Keychain secret remains `WhenUnlockedThisDeviceOnly`. The intent
requires device authentication. Neither queueing nor a cloud action grants a
native voice session, microphone access or a generic command runner.

## Home agent connector

Use a private regular-file configuration, same schema as `phone-files.py`:
`home_origin` (approved private HTTPS, or explicit loopback HTTP) and
`pairing_secret_file` (private file). No secret values belong in CLI arguments.

```
python scripts/phone-reminders.py --config /private/connector.json \
  --id CALLER_GENERATED_UUID --title 'Review downloaded files'
python scripts/phone-reminders.py --config /private/connector.json \
  --operation CALLER_GENERATED_UUID
```

The CLI shares the reviewed no-redirect/no-environment-proxy transport with the
file connector. It does not confirm or save a reminder on behalf of the phone.

## Phone qualification after installation

Use a disposable, clearly named test reminder chosen by the owner. First enable
Reminders in Actions; denial must leave creation unavailable. Queue one fixture
and verify that no reminder exists before confirmation. Cancel once; then review
and explicitly approve. Check the exact title/time/default list in Reminders and
the home receipt. Do not delete owner data during testing.

Then leave a different app foreground and invoke a Shortcut containing the
HomeVoice review action. Verify Siri/Shortcuts shows exact content and saves only
after confirmation, without foregrounding HomeVoice. Test expired proposals and
network interruption without automatic duplicate creation. The phone must remain
authenticated; unattended locked-phone/background wake is not claimed.

## Research trail (2026-12-05)

Decision: prefer a supported typed OS adapter with user-invoked background
execution; keep remote delivery/wake distinct from the action itself.

- Apple's [App Intent foreground policy](https://developer.apple.com/documentation/appintents/appintent/openappwhenrun)
  supports the iOS 16 deployment target. Newer systems prefer `supportedModes`;
  the current SDK-compatible implementation uses `openAppWhenRun = false`.
- Apple's [confirmation API](https://developer.apple.com/documentation/appintents/appintent/requestconfirmation(result:confirmationactionname:showprompt:))
  supplies a system confirmation before the immutable fetched action is claimed.
- [EventKit Reminders permission](https://developer.apple.com/documentation/eventkit/ekeventstore/requestfullaccesstoreminders(completion:))
  requires read/write consent (iOS 17+); iOS 16 uses the older request-access API.
- [Background strategies](https://developer.apple.com/documentation/backgroundtasks/choosing-background-strategies-for-your-app)
  distinguish bounded/scheduled work from continuous foreground execution.
- [Continued processing](https://developer.apple.com/documentation/backgroundtasks/bgcontinuedprocessingtask)
  is a future SDK-26 route for visible, user-started long work, not silent remote wake.
- [Shortcuts URL behavior](https://support.apple.com/guide/shortcuts/open-create-and-run-a-shortcut-apda283236d7/ios)
  does not meet the independent background-operation requirement.

Evidence levels: current primary API documentation; actual protocol + filesystem
checks; native compilation/metadata/preview evidence when CI completes. Physical
EventKit/Siri/other-app behavior remains a separate, unqualified level.

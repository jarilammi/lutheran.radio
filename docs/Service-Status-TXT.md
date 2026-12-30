# Informational service-status TXT

This note is for the operator who publishes DNS for Lutheran Radio. The record is information only. It cannot stop, block, delay, cancel, or retry playback.

The app looks up `servicestatus.siikkari.net` only after a terminal playback failure is already visible on the main window. A missing, unsigned, or unexpected record leaves today's failure wording unchanged. Play never waits for this lookup and never reads its result.

Forks must use their own domain. Change ``SecurityConfiguration/serviceStatusDomain`` in that fork. Do not reuse `servicestatus.siikkari.net`.

## Record format (version 1)

- Owner name `servicestatus.siikkari.net`, type TXT, one record, one string, ASCII, at most 255 bytes.
- `v=1 state=<security|outage|closed>` with an optional ` until=<YYYY-MM-DD>` (UTC, end of day).
- `security`: temporarily closed while a security issue is handled. `until` is required.
- `outage`: an unplanned outage of unknown length. `until` is required.
- `closed`: the service has closed permanently. `until` is not allowed.
- Ignore the record and show nothing extra if any of these apply: more than one TXT string or record; an unknown `v`, an unknown or repeated key, or an unknown state; `until` missing where required, present where not allowed, already past, or more than 31 days from now; malformed, oversized, or non-ASCII. Anything unexpected means "no information", never an error the listener sees.
- Never display, log in release builds, or act on any text from the record. Never read a URL, phone number, or message from it. The only output is one of three enum values or nil.

Keys must appear in that order: `v`, then `state`, then optional `until`. Tokens are separated by a single ASCII space. Keys and values are lowercase. `until` is a UTC calendar day and stays valid through 23:59:59 UTC on that day. The day may be today, and it may be at most 31 UTC days after today.

The listener sees one of three catalog lines, never the record text:

- `security` → `service_status_security`
- `outage` → `service_status_outage`
- `closed` → `service_status_closed`

Those lines sit under the existing failure status on the main window only. Widget and Live Activity stay unchanged. Even with `closed`, Play and every other control keep working.

## Zone must be DNSSEC-signed

`siikkari.net` must stay DNSSEC-signed. The app accepts the TXT only when the answer is Secure, or when the system query returns no callback and local verification of the signed RRset succeeds. An unsigned or bogus answer is ignored.

The security-model allow-list stays on `securitymodels.siikkari.net` and is a separate name. This record is not an allow-list entry and is not a substitute for `expectedSecurityModel`.

## Zone-file examples

Replace the `until` date with a UTC day that is today or at most 31 days ahead. Publish only one of these records at a time.

Temporary security closure:

```
servicestatus.siikkari.net. 300 IN TXT "v=1 state=security until=2027-01-15"
```

Unexpected outage:

```
servicestatus.siikkari.net. 300 IN TXT "v=1 state=outage until=2027-01-15"
```

Permanent close:

```
servicestatus.siikkari.net. 300 IN TXT "v=1 state=closed"
```

After publishing, confirm the signed answer:

```bash
dig +short +dnssec TXT servicestatus.siikkari.net
# Look for: the TXT string, and an RRSIG covering that name
```

## Remove the record

Delete the TXT. After caches expire, the app goes back to the generic failure message. No app update is required.

## Lookup limits

- The system query asks for the fixed name `servicestatus.siikkari.net`. No account or tracking identifier is sent.
- The same resolvers as the security-model check: the device resolver, and if that query returns no reply, `security.cloudflare-dns.com` then `dns.quad9.net`. Local verification may also ask those resolvers for the signing records in the chain.
- At most one lookup per 10 minutes. No retry loop.
- The system DNS query waits 5 seconds. If that query returns no reply, local verification may continue. Each pinned HTTPS request is bounded at 4 seconds. Play never waits for the lookup.
- The result stays in memory only. The displayed line is dropped when playback starts successfully, and when the listener pauses. Path loss that still shows the no-internet failure keeps the line. When the network returns, playback stays paused until Play, and a shown line stays. Failure teardown does not hide a line that is already showing. The in-memory result may be reused for a later visible failure inside the 10-minute window without a second query. The app terminating drops the result.
- The lookup does not run on a healthy launch, during play, in the background, from the widget, from App Intents or Siri, or from the Live Activity. A terminal failure that is already visible on the active main window may start it, including a security lock or a stream failure that paints chrome without a separate status key.

## See also

- ``SecurityConfiguration/serviceStatusDomain``
- ``ServiceStatusLookup``
- ``ServiceStatusRecordParser``
- [Why DNS TXT Records?](../README.md#why-dns-txt-records)
- Privacy policy: [`privacy-policy.html`](privacy-policy.html)

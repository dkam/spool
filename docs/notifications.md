# Notifications

Spool can push to an [ntfy](https://ntfy.sh) topic when a customer writes in,
so nobody has to keep the inbox open. One push per message: `New ticket #12` or
`Reply on #12`, with a link to the message.

Set `SPOOL_NTFY_URL` to the topic's full URL, and `SPOOL_NTFY_TOKEN` if the
topic needs one. The URL is the whole switch: unset, nothing is queued or sent.
To check the settings:

```console
$ bin/rails ntfy:test
```

## What it doesn't say

Not the customer's name or address, the subject, or any of the message. A push
passes through a server that may not be yours, shows on a lock screen, and can
be read by anyone who can read the topic. The link leads to Spool, which asks
for a sign-in.

On a server without access control, such as a free topic on ntfy.sh, knowing the
topic's name is enough to read it. Pick one that can't be guessed. `Ntfy` never
quotes the URL in an error, as errors go to Splat.

## What isn't pushed

- Mail `LoopGuard` turns away: auto-replies, bounces, and bulk and list mail.
- A duplicate, which is stored once and pushed once.
- A ticket tagged spam, which a blocked sender's is on arrival. It's checked
  again when the push is sent.
- Mail that reached the mailbox more than 24 hours ago. Pointing
  `SPOOL_JMAP_FOLDER` at a new folder reads it from the beginning, and would be a
  push for every message in it. It goes by the mailbox's `receivedAt`, not the
  `Date` header, so a sender with a wrong clock is still heard.

## How it's sent

`Ingest::Inbound.ingest` queues a `NewMessagePushJob` once the message is
committed, and the worker sends it from `spool.activejob`. Mail never waits for
ntfy and never fails because of it: if the push can't be queued, that's logged
and reported, and the message is in.

When ntfy is down, unreachable or rate limiting, the job is tried eight times
over a bit more than an hour, then reported to Sentry once and dropped. A refusal
(a bad token, a wrong URL) is reported straight away, as trying again won't help.
Either way the ticket is in the inbox.

A push can be lost: if the worker is killed between committing a message and
queueing its push, nothing sends it later. It can also arrive twice, if ntfy took
it but the answer was lost. Neither matters enough to keep track of what was
pushed.

This is for new mail. When mail *stops*, Splat's `jmap-poll` monitor says so.

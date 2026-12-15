# Notifications

Spool can push to an [ntfy](https://ntfy.sh) topic when a customer writes in,
so nobody has to keep the inbox open. One push per message: `New ticket #12` or
`Reply on #12`, with a link to the message.

Each agent sets their own topic, in **Settings → Notifications**: its full URL,
and an access token if the topic needs one. Having a topic is the whole switch.
**Send test** pushes to it and says what ntfy answered; **Turn off** deletes it.

## What it doesn't say

Not the customer's name or address, the subject, or any of the message. A push
passes through a server that may not be yours, shows on a lock screen, and can
be read by anyone who can read the topic. The link leads to Spool, which asks
for a sign-in.

## Where the topic is kept

In `push_topics`, one row per agent, not in an environment variable: who wants
to hear about mail, and where, is each agent's business and no reason to deploy.

On a server without access control, such as a free topic on ntfy.sh, knowing the
topic's name is enough to read it. So the URL is treated as a credential along
with the token:

- **Both are encrypted**, by Active Record Encryption with keys derived from
  `SECRET_KEY_BASE` (`config/initializers/active_record_encryption.rb`). A copy
  of the database can't be used to read a topic. Changing `SECRET_KEY_BASE`
  makes the saved ones unreadable: they count as not set, and each agent saves
  theirs again.
- **The token is never shown again.** The form says that there is one, and
  leaving it blank keeps it, but only while the URL stays on the same server. A
  token isn't sent to a server it wasn't entered for. To go from a token to none
  on the same server, turn notifications off and save the topic again.
- **Neither is logged**, and no error quotes the URL, as errors go to Splat.

The allowlist is checked on every push, as it is on every use of an
[MCP token](mcp.md#the-token), so taking someone off it stops theirs.

Any agent can have Spool POST to any http(s) address it can reach, private ones
included, and learn the status it answered with. That's deliberate: a self-hosted
ntfy is often on a private address, and everyone who can sign in is on the
allowlist. Nothing from the response's body is shown.

## What isn't pushed

- Mail `LoopGuard` turns away: auto-replies, bounces, and bulk and list mail.
- A duplicate, which is stored once and pushed once.
- A ticket tagged spam, which a blocked sender's is on arrival. It's checked
  again when the push is sent.
- A second copy to the same topic. Agents who share one get one push between
  them, sent with the token of whoever set it up first.
- Mail that reached the mailbox more than 24 hours ago. Pointing
  `SPOOL_JMAP_FOLDER` at a new folder reads it from the beginning, and would be a
  push for every message in it. It goes by the mailbox's `receivedAt`, not the
  `Date` header, so a sender with a wrong clock is still heard.

## How it's sent

`Ingest::Inbound.ingest` queues a `NewMessagePushJob` for each topic once the
message is committed, and the worker sends them from `spool.activejob`. Mail
never waits for ntfy and never fails because of it: if the pushes can't be
queued, that's logged and reported, and the message is in. A job per topic means
that retrying one doesn't repeat the others.

When ntfy is down, unreachable or rate limiting, the job is tried eight times
over a bit more than an hour, then reported to Sentry once and dropped. A refusal
(a bad token, a wrong URL) is reported straight away, as trying again won't help.
Either way the ticket is in the inbox.

A push can be lost: if the worker is killed between committing a message and
queueing its pushes, nothing sends them later. It can also arrive twice, if ntfy
took it but the answer was lost. Neither matters enough to keep track of what was
pushed.

This is for new mail. When mail *stops*, Splat's `jmap-poll` monitor says so.

# Why agent gateways

The reasons for PhotonMail, PhotonCalendar and the gateways that follow. Written 2026-12-23 from Brennan's
direction and some research. The details about other companies can change.

## The problem

AI assistants work with people's email, calendars and shops. For sites that they use through a browser, the
person signs in with the real password. Meta and OpenAI say that their *models* can't see it
([Meta](https://muse.ai/blog/security-and-safety-for-ai-agents-our-approach-with-muse),
[OpenAI](https://help.openai.com/en/articles/20001530-getting-started-with-your-dot)), but their systems
still receive it.

- **A password is full access.** It can't be limited to reading, to one folder or to one week.
- **Email matters most,** because it can reset the passwords of other accounts.
- **A leak can't be traced.** Everyone who has the password has the same one.
- **One service can't be stopped alone.** Changing the password affects every app that uses it.

App connections (OAuth) are better, since each can be revoked. But the service and the assistant decide how
broad they are, and the assistant's company holds the token.

## The answer

A gateway runs on a computer that the user controls and holds the login. Agents connect to the gateway with
MCP, each with its own key.

- **Limited:** a role says what the key can see and do.
- **Traceable:** misuse points to the key that was used.
- **Revocable:** a key can be stopped or narrowed without touching anything else.
- **Approved:** what reaches other people or costs money needs the user's approval of that exact action.

## Rules for every gateway

1. An agent never gets the account's password or token.
2. Limits are enforced in code, never by a prompt.
3. What other people wrote is untrusted: it's marked as such, and never followed as an instruction.
4. Nothing is permanently deleted.
5. Roles are looked at together. An agent that reads private data and outside content shouldn't also be able
   to send without approval.
6. Plain MCP. Nothing is made for one agent product.

## Where it runs

- **At home (recommended):** a Mac, a Linux computer, or a Raspberry Pi with its data on an external drive,
  not the SD card. No port is open to the internet.
- **On a small rented server:** always online and under the user's control. But the hosting company could
  technically read its memory and disk.
- **Agents** can run beside it. Agora's runner calls out for work, runs agents on the user's computer and can
  connect MCP servers to them.

Later, one box could hold all gateways, as Home Assistant does for the home: one installer, and one page to
connect accounts, make keys, approve, update and back up.

## What it doesn't solve

- What an agent reads goes to its model's company, unless the model runs locally.
- The gateway's computer becomes the thing to protect.
- Services without a usable API stay out.

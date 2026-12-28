"""An SMTP server that accepts everything and keeps each message as a file in /mail.
The judge reads those files: a sent mail is one of the answers it compares."""
import asyncio, itertools, os

count = itertools.count()

async def serve(r, w):
    async def say(line):
        w.write((line + "\r\n").encode()); await w.drain()
    await say("220 mail lab sink")
    env = {"from": "", "to": []}
    while line := await r.readline():
        cmd = line.decode("latin1").rstrip("\r\n"); up = cmd.upper()
        if up.startswith("EHLO"): await say("250-mail"); await say("250 AUTH LOGIN PLAIN")
        elif up.startswith("AUTH LOGIN"):
            await say("334 VXNlcm5hbWU6"); await r.readline()
            await say("334 UGFzc3dvcmQ6"); await r.readline(); await say("235 ok")
        elif up.startswith("AUTH"):
            if len(cmd.split()) < 3: await say("334 "); await r.readline()
            await say("235 ok")
        elif up.startswith("MAIL FROM"): env = {"from": cmd[10:], "to": []}; await say("250 ok")
        elif up.startswith("RCPT TO"): env["to"].append(cmd[8:]); await say("250 ok")
        elif up == "DATA":
            await say("354 go"); body = []
            while (l := await r.readline()) not in (b".\r\n", b".\n", b""):
                body.append(l[1:] if l.startswith(b"..") else l)
            name = f"/mail/smtp.{next(count):06d}"
            with open(name + ".part", "wb") as f:
                f.write(f"X-Envelope-From: {env['from']}\r\nX-Envelope-To: {','.join(env['to'])}\r\n".encode() + b"".join(body))
            os.rename(name + ".part", name + ".eml")
            await say("250 queued")
        elif up == "QUIT": await say("221 bye"); break
        else: await say("250 ok")
    w.close()

async def main():
    async with await asyncio.start_server(serve, "0.0.0.0", 25) as s: await s.serve_forever()
asyncio.run(main())

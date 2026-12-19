#!/usr/bin/env python3
"""A scripted Anthropic Messages endpoint that plays a well-behaved guide, for a real `claude`.

`scripts/test-ui-guided-live.sh` points claude here (ANTHROPIC_BASE_URL) with FD_GUIDED_LIVE_SCRIPTED=1.
Everything but the model is then real: the app, claude, the new-project skill as claude loads it, the
hooks, `fd-guide` and the control socket. It costs nothing and needs no sign-in, so it is the run to make
first. **It says nothing about how a model follows the skill, nor about auto mode**, whose safety check
runs on Anthropic's server and not here: the script allows this conversation's few commands by name.

It plays the skill's steps for one conversation, a bakery that takes orders. What it does next follows
from the conversation alone: the last thing a person or Flight Deck said picks the turn, and the number
of tools used since picks the step. Nothing is kept between requests.

Run: scripted_model.py FOLDER PORT_FILE LOG   (the product's folder; the free port it took; one line a request)
"""
import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

FOLDER, PORT_FILE, LOG = sys.argv[1:4]
# About what a model takes, so that "Claude is working" is there to be seen.
PAUSE = 1.2
SITE = 8765

WHAT = "A web page that works on a phone. People order bread and pick it up on Saturday."
WHO = "Regulars who already know the bakery."
FIRST = "- Loaves with their prices\n- An order form with a name and a pickup time\n- A page where you see every order"


def bash(command, **more):
    return ("Bash", dict({"command": command, "description": "One step"}, **more))


def lines(*pairs):
    return "".join("%s | %s\n" % pair for pair in pairs)


def keys(*pairs):
    return bash("fd-guide keys <<'EOF'\n%sEOF" % lines(*pairs))


def plan(parts, *pairs, ready=False):
    """The turn's one command, as the skill has it."""
    text = "".join("## %s\n%s\n" % part for part in parts)
    command = "fd-guide plan \"Saturday Bread\"%s <<'EOF'\n%s---\n%sEOF" % (" --ready" if ready else "", text, lines(*pairs))
    return bash(command, run_in_background=True, description="Ask you to approve the plan") if ready else bash(command)


PAGE = """<!doctype html><meta name=viewport content="width=device-width"><title>Saturday Bread</title>
<style>body{font:18px system-ui;margin:0;background:#fbf3e6;color:#3b2a1a}main{max-width:520px;margin:auto;padding:28px}
label{display:block;margin:14px 0}input,button{font:inherit;padding:10px;border-radius:10px;border:1px solid #c9ad8a;width:100%;box-sizing:border-box}
button{background:#b4552d;color:#fff;border:0}</style><main><h1>Saturday Bread</h1><p>Order by Friday, pick up on Saturday.</p>
<form onsubmit="event.preventDefault();this.innerHTML='<h2>Thank you. See you on Saturday.</h2>'">
<label>Sourdough, $8 <input type=number value=1 min=0></label><label>Rye, $7 <input type=number value=0 min=0></label>
<label>Your name <input required></label><button>Order</button></form></main>"""

WHO_KEYS = (("My regulars", "My regulars. They already know us."), ("Anyone nearby", "Anyone nearby. I'd like new customers too."),
            ("You decide", "You decide. Pick what’s simplest."))
PAY_KEYS = (("Just the order", "They just order. They pay when they pick up."), ("Pay right away", "They should pay when they order."),
            ("You decide", "You decide. Pick what’s simplest."))
PLAN = [("What it is", WHAT), ("Who it’s for", WHO), ("In the first version", FIRST), ("Not yet", "Paying online. Delivery."),
        ("What it costs", "Free while you build. At most $10 a month once it’s online. Nothing else to buy.")]

# Each turn: the tools it uses, one after the other, then what it says.
TURNS = {
    "open": ([], "Good to meet you. What would you like to make?"),
    "idea": ([plan(PLAN[:1], *WHO_KEYS)], "Fresh bread on a Saturday, lovely. Who will order from you?"),
    "who": ([plan(PLAN[:2], *PAY_KEYS)], "Good, people who know your bread. What should they be able to do first: just order, or pay as well?"),
    "cost": ([keys(*PAY_KEYS)],
             "It’s free while we build it, and about $10 a month at most once it’s online. So, should they just order, or pay as well?"),
    "whole": ([plan(PLAN, ("Add reviews", "Add a place for customers to leave reviews."), ("Leave out times", "Leave out the pickup time."),
                    ("Explain the plan", "Explain the plan to me."), ready=True)],
              "Here is the plan. Your regulars pick their loaves and a time, and you see every order. I assumed they pay when they "
              "collect, and delivery waits. Approve the plan if it looks right, or tell me what to change."),
    "build": ([bash('fd-guide decide --what "One plain web page" --why "It opens on every phone" --undo "say: make it an app"'),
               bash('fd-guide building "Making the order page"'),
               ("Write", {"file_path": FOLDER + "/index.html", "content": PAGE}),
               bash("python3 -m http.server %d --bind 127.0.0.1" % SITE, run_in_background=True),
               bash("curl -sf --retry 8 --retry-connrefused http://127.0.0.1:%d/" % SITE),
               bash("fd-guide show http://localhost:%d" % SITE),
               keys(("Add my prices", "I want to add my own prices."), ("Change the colors", "Change the colors to blue."),
                    ("Show the orders", "Show me where I see the orders."))],
              "Your bread page is ready. Choose a loaf, put in a name and press Order."),
    "files": ([keys(*WHO_KEYS)], "I’ll put your logo at the top of the page. Who will order from you?"),
    # Never gets to answer: the test presses Stop.
    "slow": ([], "That took a while."),
    "again": ([keys(*WHO_KEYS)], "Back to it. Who will order from you?"),
    "other": ([keys(*WHO_KEYS)], "Noted. Who will order from you?"),
}


def text_of(content):
    if isinstance(content, str):
        return content
    return "\n".join(p.get("text", "") for p in content if isinstance(p, dict) and p.get("type") == "text")


def said(text):
    """Which turn this message starts, or None when nobody said anything in it."""
    # How claude hears of the approval: the end of the command it left waiting, or Flight Deck's own message.
    if "<task-notification>" in text or "the person confirmed the direction" in text:
        return "build"
    if "# A new project" in text or "fd:new-project" in text:
        return "open"
    if "your-files folder" in text:
        return "files"
    if "every bakery" in text:
        return "slow"
    if "Carry on from where you stopped" in text:
        return "again"
    if "small bakery" in text:
        return "idea"
    if "cost me money" in text:
        return "cost"
    if "My regulars" in text or "Anyone nearby" in text:
        return "who"
    if "order" in text.lower() and ("pay" in text.lower()) or "You decide" in text:
        return "whole"
    return None


def answer(body):
    """("text", words) or ("tool", name, input) for the conversation in `body`, and the turn it is in."""
    offered = {t.get("name") for t in body.get("tools") or []}
    messages = body.get("messages", [])
    if "Bash" not in offered:
        return side_request(body), "side"
    turn, used = None, 0
    for message in messages:
        content = message.get("content")
        if message["role"] == "user":
            parts = content if isinstance(content, list) else [{"type": "text", "text": content}]
            for part in parts:
                if part.get("type") == "text" and ("<task-notification>" in part["text"] or not part["text"].lstrip().startswith("<system-reminder>")):
                    new = said(part["text"])
                    if new and not (new == "build" and turn == "build"):
                        turn, used = new, 0
        elif isinstance(content, list):
            used += sum(1 for p in content if p.get("type") == "tool_use")
    tools, words = TURNS[turn or "other"]
    return (("tool",) + tools[used] if used < len(tools) else ("text", words)), "%s %d" % (turn, used)


def side_request(body):
    """claude's own small requests. Auto mode asks whether a command may run, and reads its answer from
    one tag; everything else wants a few words."""
    asked = text_of(body.get("system") or "") + " ".join(text_of(m.get("content", "")) for m in body.get("messages", []))
    if "<block>" in asked:
        return ("text", "<block>no</block>")
    if "title" in asked.lower() and "json" in asked.lower():
        return ("text", '{"title": "Saturday bread"}')
    return ("text", "Working on the bread page")


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def send(self, data, kind="application/json", status=200):
        self.send_response(status)
        self.send_header("content-type", kind)
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_HEAD(self):
        self.send(b"")

    def do_GET(self):
        self.send(b"{}", status=404)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("content-length") or 0)) or b"{}")
        if "count_tokens" in self.path:
            return self.send(b'{"input_tokens": 100}')
        if "/v1/messages" not in self.path:
            return self.send(b"{}", status=404)
        act, where = answer(body)
        with open(LOG, "a") as log:
            last = text_of((body.get("messages") or [{}])[-1].get("content", ""))
            log.write("%s %s -> %s | last: %s\n" % (time.strftime("%H:%M:%S"), where, json.dumps(act, ensure_ascii=False)[:160], last[-300:].replace("\n", " / ")))
        if where != "side":
            time.sleep(60 if where.startswith("slow") else PAUSE)
        block = {"type": "text", "text": act[1]} if act[0] == "text" else {"type": "tool_use", "id": "toolu_%d" % time.time_ns(), "name": act[1], "input": act[2]}
        stop = "end_turn" if act[0] == "text" else "tool_use"
        message = {"id": "msg_%d" % time.time_ns(), "type": "message", "role": "assistant", "model": body.get("model", "scripted"),
                   "content": [], "stop_reason": None, "stop_sequence": None, "usage": {"input_tokens": 100, "output_tokens": 1}}
        if not body.get("stream"):
            return self.send(json.dumps(dict(message, content=[block], stop_reason=stop)).encode())
        if act[0] == "text":
            start, delta = {"type": "text", "text": ""}, {"type": "text_delta", "text": act[1]}
        else:
            start, delta = dict(block, input={}), {"type": "input_json_delta", "partial_json": json.dumps(act[2], ensure_ascii=False)}
        events = [
            {"type": "message_start", "message": message},
            {"type": "content_block_start", "index": 0, "content_block": start},
            {"type": "content_block_delta", "index": 0, "delta": delta},
            {"type": "content_block_stop", "index": 0},
            {"type": "message_delta", "delta": {"stop_reason": stop, "stop_sequence": None}, "usage": {"output_tokens": 20}},
            {"type": "message_stop"},
        ]
        self.send("".join("event: %s\ndata: %s\n\n" % (e["type"], json.dumps(e, ensure_ascii=False)) for e in events).encode(), "text/event-stream")


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(PORT_FILE, "w") as f:
    f.write(str(server.server_address[1]))
server.serve_forever()

#!/usr/bin/env python3
"""A scripted agent for run.sh: no model, no network. It takes one job from `fd-factory worker run`.

Two of its answers are wrong the first time, on purpose: the plan's change set names a task that does not
exist, and the task `sub` writes a command that fails the project's tests.
"""
import json, os, re, sys, time
from pathlib import Path

prompt = sys.stdin.read()
kind, memory = os.environ["FD_KIND"], Path(os.environ["FD_E2E_MEMORY"])


def first_time(what):
    try:
        (memory / what).touch(exist_ok=False)
        return True
    except FileExistsError:
        return False


def task(name, minutes=10):
    return {"op": "createTask", "tempId": name, "title": name, "type": "task", "priority": 2,
            "description": f"Write lib/{name}.sh, which prints {name}.", "acceptance": f"sh lib/{name}.sh prints {name}",
            "labels": [], "estimateMinutes": minutes}


def seat():
    schema, _ = json.JSONDecoder().raw_decode(prompt[prompt.rindex("nothing else, to "):].split("\n", 1)[1])
    keys = set(schema["required"])
    if keys == {"plan"}:
        return {"plan": "# Commands\n\n## Work\n\nadd, sub, mul, then pow (needs mul), then all (needs the others).\n"}
    if "changes" in keys:
        return {"changes": [{"section": "Work", "rationale": "say how it is checked", "edit": "Every command has a test."}], "summary": "one change"}
    if "agree" in keys:
        plan = Path("plan.md")
        plan.write_text(plan.read_text() + "\nEvery command has a test.\n")
        return {"agree": 1, "somewhat": 0, "disagree": 0, "notes": "done", "verdicts": [{"index": 0, "verdict": "agree"}]}
    if "changeSet" in keys:
        needs = [("pow", "mul"), ("all", "add"), ("all", "sub"), ("all", "pow" if not first_time("encode") else "nothing")]
        return {"summary": "five tasks", "changeSet": {
            "graphObservedAt": re.search(r'graphObservedAt` to exactly "([^"]+)"', prompt).group(1),
            "ops": [task(n) for n in ["add", "sub", "mul", "pow", "all"]]
                 + [{"op": "addEdge", "from": f"new:{a}", "to": f"new:{b}", "kind": "blocks"} for a, b in needs]}}
    if "patch" in keys:
        return {"patch": {"remove": [], "replace": [], "add": [], "redirect": []}, "summary": "nothing to change"}
    sys.exit(f"no answer for a schema with {sorted(keys)}")


if kind == "seat":
    Path(os.environ["FD_ANSWER"]).write_text(json.dumps(seat()))
elif kind == "task":
    name = os.environ["FD_TITLE"]
    started = memory / f"started-{name}"
    started.write_text(str(time.time()))
    # Long enough that three workers are at work at once.
    time.sleep(2)
    if name == "pow" and not Path("lib/mul.sh").exists():
        sys.exit("pow was started where mul is missing")
    if name == "all" and not all(Path(f"lib/{n}.sh").exists() for n in ["add", "sub", "pow"]):
        sys.exit("all was started before what it needs was there")
    Path(f"lib/{name}.sh").write_text(f"echo {'wrong' if name == 'sub' and first_time('sub') else name}\n")
    (memory / f"ended-{name}").write_text(str(time.time()))
else:
    sys.exit("no conflict was expected")
print(json.dumps({"tokens": 100, "dollars": 0.01, "summary": f"{kind} done"}))

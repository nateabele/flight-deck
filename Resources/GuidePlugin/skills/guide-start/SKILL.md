---
name: guide-start
description: Change the direction of a guided Flight Deck project, and only of one. Use when `fd-guide brief status` says `stale`, when the person asks for something outside the approved plan, such as a new platform, payments, or a different audience, or when they want a second product or have no project folder yet. The first plan of a product is the `new-project` skill's.
---

# Changing the direction of a guided project

This skill changes an approved plan and gets the person to approve the change. It also gives each new product a folder of its own. The plan is called the brief here. Call it "the plan" when you talk to the person.

## Before you start

1. Run `fd-guide brief status`, unless this is your first reply and the session began with a line `Guide status:`, which is its answer. If `fd-guide` is not found, run `"$FLIGHTDECK_GUIDE_BIN"` in its place, here and below.
2. Continue only if it returns `guided: true`. If it does not, or neither command runs, the project is not guided. Stop using this skill and do what the person asked as you normally would.
3. If `role` is `worker`, stop using this skill. No person answers in your chat. Go on with your task.
4. If `project` is `null`, this tab is in the home folder. Never write a brief there. Go to "Give a product its own folder".
5. The brief is `.guide/direction.md` in the folder that `project` names. Use that folder even when you work in another one.
6. Go by what `brief` says:
   - `absent` or `draft`: stop using this skill. Use the `new-project` skill, which plans the product with the person.
   - `stale`: a change awaits approval. Read the brief. Then go to step 2 of "Change the direction".
   - `confirmed`: if the person asked for something outside the brief, go to "Change the direction". If they asked for a different product, go to "Give a product its own folder". If neither, stop. Do not ask anything.

## Give a product its own folder

One folder holds one product and one brief. Never write a second product's brief over the first one's.

1. Get a short name for the product. In the home folder, ask what it is called. In another product's project, take the name from the person's words and do not ask.
2. Run `mkdir -p ~/Products`. Then run `mkdir ~/Products/"NAME"`. If that fails because the folder exists, add a number to the name and try again. Never use a folder that was there before.
3. In claude, in the home folder, run `flightdeck move self ~/Products/"NAME"`. If it succeeds, Flight Deck moves this conversation into that folder. End your turn with one question: what the product is for, or who it is for if they said that. When you go on, use the `new-project` skill.
4. In every other case, or if the move fails, tell the person in one line: "Choose File > Add Project… and pick the folder NAME in Products." Then stop. The new tab starts there.

## Change the direction

1. First write the brief again with the change the person asked for in it. The brief is then `stale`, and you may ask questions again. Keep the headings the brief already has. Change only what the change touches. One short command does it, with the product's name and then the whole text. After a line `---` come up to four keys, the answers the person could give, if you ask something:

```
fd-guide plan "Saturday Bread" <<'EOF'
(the whole brief, without its first line, the name)
---
By card | They pay by card when they order.
You decide | You decide. Pick what’s simplest.
EOF
```

2. Ask only what you need to finish the change, one question at a time, in plain words. Update the brief.
3. Get the change approved, as below. If the person drops the change, put the old text back exactly and stop.

## Get the change approved

Run the same command with `--ready` after the name. Flight Deck shows the person the changed plan. Run it in the background (in claude, set `run_in_background`, and the description "Ask you to approve the change", which the person sees), tell the person in a line or two what changes, and end your turn: the command ends only when they answer, and until then they could not talk to you. If you have no background, tell them first, then run it with a long time limit. It is safe to stop waiting: the question stays up, and Flight Deck sends you the person's answer as a message. If no message comes, run the command again to wait for the same answer. Go by its exit code:

- 0: the brief is confirmed. Go to "After the approval".
- 1: the person does not want it as it is. Run `fd-guide brief status`. If it says `confirmed`, they kept the old plan: go on with that. If not, ask what to change. Change the brief. Run the command again.
- 2: Flight Deck refused, and the message says why. If it names the plan or a key, correct that and run the command again. If not, do what "any other code" says.
- 3: there is no brief. Run the command again.
- 69: nobody could be asked. In claude, go to "Approve in plan mode". In any other agent, do what "any other code" says.
- Any other code, or no answer in time: run `fd-guide brief status`. If it does not say `confirmed`, tell the person in one line that the change is not approved yet, and stop.

## Approve in plan mode

Use plan mode only after 69.

1. Call EnterPlanMode. If the person declines it, do not call it again. Tell them in one line that the change is not approved yet, and stop.
2. Write the brief in the plan file. Plan mode lets you write no other file.
3. Call ExitPlanMode. The person approves the plan or asks for changes.
4. If they ask for changes, you are still in plan mode. Change the plan file. Then do step 3 again.
5. After they approve, give the approved text to `fd-guide plan`, without `--ready`.
6. Run `fd-guide brief confirm --via plan-approval`. Never run it without an approval. If it fails, tell the person in one line and stop.

## After the approval

1. Log the change: `fd-guide decide --what "…" --why "…" --undo "say: …" [--instead "…"]`.
2. If the project folder holds `.git`, commit the guide's files and no others. In that folder, run `git add .guide` and then `git commit -m "Confirm the direction" -- .guide`. If that fails, go on.
3. Start the work in the brief. Before each piece of it, run `fd-guide building "…"` with a few plain words about it. If that fails, go on.
4. Do not ask the person anything an agent can do. Decide, and log each decision with `fd-guide decide`. When only a person can do a thing, say it in one line and stop. If `brief status` said `explain` is `more`, end each piece of work with a few plain sentences on what you did and why.

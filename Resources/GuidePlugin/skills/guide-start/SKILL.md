---
name: guide-start
description: Start or change the direction of a guided Flight Deck project, and only of one. Use when `fd-guide brief status` says `absent`, `draft` or `stale`, or when the person asks for something outside the confirmed brief, such as a new platform, payments, or a different audience. It is the only skill that asks the person questions.
---

# Starting a guided project

This skill writes the direction brief and gets the person to confirm it. It is the only place where you may ask open questions.

## Before you start

1. Run `fd-guide brief status`. If `fd-guide` is not found, run `"$FLIGHTDECK_GUIDE_BIN"` in its place, here and below.
2. Continue only if it returns `guided: true`. If it does not, or neither command runs, the project is not guided. Stop using this skill and do what the person asked as you normally would.
3. If `role` is `worker`, stop using this skill. No person answers in your chat. Go on with your task.
4. If `project` is `null`, this tab is in the home folder. Never write a brief there. Go to "Give a product its own folder".
5. The brief is `.guide/direction.md` in the folder that `project` names. Use that folder even when you work in another one.
6. Go by what `brief` says:
   - `absent`: go to "Ask".
   - `draft`: read the brief. Ask only for what is missing. Then confirm it.
   - `stale`: a change awaits confirmation. Read the brief. Then go to step 2 of "Change the direction later".
   - `confirmed`: if the person asked for something outside the brief, go to "Change the direction later". If they asked for a different product, go to "Give a product its own folder". If neither, stop. Do not ask anything.

## Give a product its own folder

One folder holds one product and one brief. Never write a second product's brief over the first one's.

1. Get a short name for the product. In the home folder, ask what it is called. In another product's project, take the name from the person's words and do not ask.
2. Run `mkdir -p ~/Products`. Then run `mkdir ~/Products/"NAME"`. If that fails because the folder exists, add a number to the name and try again. Never use a folder that was there before.
3. In claude, in the home folder, run `flightdeck move self ~/Products/"NAME"`. If it succeeds, Flight Deck moves this conversation into that folder. End your turn with the first question of "Ask". When you go on, start this skill again from step 1 of "Before you start".
4. In every other case, or if the move fails, tell the person in one line: "Choose File > Add Project… and pick the folder NAME in Products." Then stop. The new tab starts there.

## Ask

If the person has not said what they want yet, ask only this: "What would you like to make?" Otherwise ask what you still need to know about what the product is for and who uses it. Ask in plain words. Ask one question at a time. Keep the person's own words. Do not ask about code, tools or hosting. You decide those.

Ask a follow-up only when you cannot write a section without the answer. Stop asking when you can write all five sections. Then write the brief, and confirm it.

## Write the brief

Write these five sections. Keep them short. Use plain words.

1. **Product.** What the product is and who it is for, in the person's words.
2. **Stack.** The chosen stack and why. Until the stack catalog exists, write: "to be chosen from the catalog".
3. **Scope.** What is in scope now. What is later or out.
4. **Cost.** Free tiers while you build. Name a monthly ceiling for metered costs. Until `flightdeck need` exists, state each paid upgrade and each new recurring cost in one line in the brief.
5. **Cares.** Anything the person said they care about: look, tone, platforms.

## Confirm in claude

1. Call EnterPlanMode. If the person declines it, do not call it again. Use "Confirm in any other agent".
2. Write the brief in the plan file. Plan mode lets you write no other file.
3. Call ExitPlanMode. The person approves the plan or asks for changes.
4. If they ask for changes, you are still in plan mode. Change the plan file. Then do step 3 again.
5. After they approve, copy the approved text into `.guide/direction.md`.
6. Run `fd-guide brief confirm --via plan-approval`. Never run it without an approval. If it fails, tell the person in one line and stop.
7. Go to "After a confirmation".

## Confirm in any other agent

Run `fd-guide brief request-confirm`. Flight Deck shows the person one card. The command ends when they answer, so give it a long time limit. It is safe to stop waiting: the card stays up, and Flight Deck sends you the person's answer as a message. If no message comes, run the command again to wait for the same card. Go by its exit code:

- 0: the brief is confirmed. Go to "After a confirmation".
- 1: the person wants to keep editing. Ask what to change. Change the brief. Run the command again.
- 2: Flight Deck refused, and the message says why. If the brief is too long, shorten it and run the command again. If not, do what 69 says.
- 3: there is no brief. Write it. Run the command again.
- 69, any other code, or no answer in time: run `fd-guide brief status`. If it does not say `confirmed`, tell the person in one line that the brief is not confirmed yet, and stop.

## Change the direction later

1. First write the change the person asked for into `.guide/direction.md`. The brief is then `stale`, and you may ask questions again.
2. Ask only what you need to finish the change. Update the brief.
3. Confirm it, the same way as above. If the person drops the change, put the old text back exactly and stop.

## After a confirmation

1. If you changed an earlier brief, log the change: `fd-guide decide --what "…" --why "…" --undo "say: …" [--instead "…"]`.
2. If the project folder holds `.git`, commit the guide's files and no others. In that folder, run `git add .guide` and then `git commit -m "Confirm the direction" -- .guide`. If that fails, go on.
3. Start the work in the brief. Do not ask the person anything an agent can do. Decide, and log each decision with `fd-guide decide`. When only a person can do a thing, say it in one line and stop. If `brief status` said `explain` is `more`, end each piece of work with a few plain sentences on what you did and why.

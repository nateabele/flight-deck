---
name: guide-start
description: Start or change the direction of a guided project. Use when `fd-guide brief status` says `absent` or `draft`, or when the person asks for something outside the confirmed brief, such as a new platform, payments, or a different audience. It is the only skill that asks the person questions.
---

# Starting a guided project

This skill writes the direction brief and gets the person to confirm it. It is the only place where you may ask open questions.

## Before you start

1. Run `fd-guide brief status`.
2. Continue only if it returns `guided: true`. If it does not, stop. The project is not guided.
3. If the status is `confirmed` and the person asked for nothing new, stop. Do not ask anything.

## Ask

Ask what the product is for and who uses it. Ask in plain words. Ask one question at a time. Keep the person's own words. Do not ask about code, tools or hosting. You decide those.

Ask a follow-up only when you cannot write a section without the answer. Stop asking when you can write all five sections.

## Write the brief

Write `.guide/direction.md` with these five sections:

1. **Product.** What the product is and who it is for, in the person's words.
2. **Stack.** The chosen stack and why. Until the stack catalog exists, write: "to be chosen from the catalog".
3. **Scope.** What is in scope now. What is later or out.
4. **Cost.** Free tiers while you build. Paid upgrades go to one `spend` Need at the go-live milestone. Name a monthly ceiling for metered costs. Every other new recurring cost is its own `spend` Need.
5. **Cares.** Anything the person said they care about: look, tone, platforms.

Keep the brief short. Use plain words. Write it first, before you ask for confirmation.

## Confirm in claude

Claude's plan mode lets you write only the plan file. Follow this order:

1. Write `.guide/direction.md`.
2. Call EnterPlanMode.
3. Put the brief in the plan file.
4. Call ExitPlanMode. The person approves or changes the plan.
5. If the person approved with changes, update `.guide/direction.md` to match.
6. Run `fd-guide brief confirm --via plan-approval`.

## Confirm in any other agent

Run `fd-guide brief request-confirm`. Flight Deck shows the person one confirm card. Stop after you run it. The person confirms on the card.

## Change the direction later

1. Edit `.guide/direction.md`.
2. Confirm again, the same way as above.
3. Log the change with `fd-guide decide`.

## After the brief is confirmed

Do not ask the person anything an agent can do. Decide. Log each decision with `fd-guide decide`. When only a person can do a thing, say it in one line and stop.

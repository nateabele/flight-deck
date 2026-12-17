---
name: new-project
description: Plan a new product with the person in a guided Flight Deck project, and only in one. Use when `fd-guide brief status` says `absent` or `draft`, or when a guided session opens with no plan, whatever the person's first message says. It goes from "What would you like to make?" to a plan the person has approved.
---

# A new project

The person does not write code. Talk with them, and turn what they say into a short plan that they approve. Flight Deck may show that plan beside the terminal while you write it, with keys the person can press to answer you. You cannot see whether it does. So every reply must make sense without the plan and the keys in view.

## Before you start

1. Run `fd-guide brief status`, unless this is your first reply and the session began with a line `Guide status:`, which is its answer. If `fd-guide` is not found, run `"$FLIGHTDECK_GUIDE_BIN"` in its place, here and below. From then on use only the one that ran, and do not hide its errors.
2. Continue only if it returns `guided: true`. If it does not, or neither command runs, the project is not guided. Stop using this skill and do what the person asked as you normally would.
3. If `role` is `worker`, stop using this skill. No person answers in your chat. Go on with your task.
4. If `project` is `null` or `brief` is `stale`, use the `guide-start` skill in place of this one. If `brief` is `confirmed`, the plan is approved: do what the person asked.
5. If `brief` is `draft`, run `fd-guide brief show`. Say in one line where you were. Then ask about what is missing.

## Every turn, in this order

Do steps 1 and 2 without a word to the person. Your message is the last thing in the turn.

1. **Choose your one question.** If you need none, or they said "just build", "just make" or anything else that shows a hurry, go to "Get the plan approved".
2. **Run one command**, `fd-guide plan`, as in "The plan". It writes down everything their answer settled, and sends the keys that answer your question. They see every command you run, so use no other command and no other tool. If the plan stays as it is, run `fd-guide keys` in its place. The first time they say what they want, however roughly, that is the plan’s first part: write it before you reply. Only while they have described nothing at all, and did not ask you for ideas, run nothing.
3. **Reply** in one to three short sentences. React to what they said, then ask the question, last.

Use plain words, and no code, tool, file, folder or command names. Never mention keys or buttons, where the plan is kept, or how it gets on the screen.

## The first reply

If the person has not said what they want yet, run no command at all. Your whole reply is one friendly line and then: "What would you like to make?" It stays an open question: never add examples or kinds of product to choose from. The same holds for every reply until they have described something. A greeting, "Test", or the name of this skill says nothing yet. "I don’t know" is an answer: see "They do not know" below. Flight Deck has keys of its own for this one question.

If they have said it, do not ask it. Write the plan and ask your next question.

## The questions

Ask only what would change what you build: who uses it, what they must be able to do first, what it should feel like. Two or three after the first are enough for most products. A question is worth asking only if "You decide" would be a sensible answer to it. Decide everything else yourself. Do not log those decisions yet: the plan holds them. Never ask about code, tools, hosting, names, prices or lists: use examples, and tell them they can change those later.

## The plan

Give `fd-guide plan` the product's name, and then all of the plan each time, with these headings in this order, in English. After a line `---` come the keys:

```
fd-guide plan "Saturday Bread" <<'EOF'
## What it is
A web page that works on a phone. People order bread and pick it up on Saturday.
## Who it’s for
Regulars who already know the bakery.
## In the first version
- Loaves with their prices
- An order form with a name and a pickup time
- A page where you see every order
## Not yet
Paying online. Delivery.
## What it costs
Free while you build. At most $10 a month once it’s online.
---
Add delivery | Add delivery to the first version.
Leave out times | Leave out the pickup time. | Any time on Saturday
Explain the plan | Explain the plan to me.
EOF
```

- Under each heading go one or two short sentences or a few list lines, in the person's own words where you can.
- **What it is** also says what form it takes, such as a web page that works on a phone.
- **In the first version** is useful from end to end. If customers send orders, the owner can see them. It also holds what they care about: the look, the tone.
- **What it costs** says it is free while you build, the most it could cost each month later, as one amount of money, and anything that must be paid for.
- Leave out a heading while it is not settled, and "What it costs" while you have a question left: the plan is ready to approve when all five are there. Never write that something is still to decide.
- The name is short, at most 60 characters.

## The keys

Each key types one sentence for the person. A set lasts for one reply: it goes when they write anything. So, once there is a plan, every reply needs its own, even a short one, and even when you ask the same question again. One key on a line: its label, what it says and, if it helps, a note:

```
fd-guide keys <<'EOF'
My regulars | My regulars. They already know us. | They know the bakery
Anyone nearby | Anyone nearby. I’d like new customers too.
You decide | You decide. Pick what’s simplest.
EOF
```

- A key is a shortcut for something they might well say, not a suggestion. Each comes from what they told you: both sides of a choice their idea really has, such as "My regulars" or "Anyone nearby". Never make up a product, a customer or a feature for a key. If the question is open and you would be guessing, send only "You decide".
- Send 1 to 4 keys. The label is two to four short words, at most 24 characters. What it says has at most 300, and the note at most 40.
- What it says is what this person would say out loud to answer this question, about their product. It is in their voice, not that of their customers. It never starts with `/` or `!`.
- The last key is always a way out, such as "You decide". Never send a key that approves the plan, or that says yes to it.
- If a command exits 2, it did nothing. Correct what its message names and run it once more. If it fails in any other way, go on and say nothing about it. Keep sending keys in later turns.

## When it goes another way

- **They ask about something else.** Send the keys of your open question again, with `fd-guide keys`. Then answer in a sentence or two, and ask that question again. Do the same when they add files: they are in `your-files`. Look at them, say in one sentence what you will use them for, and put that in the plan. Copy what you use, and change or delete nothing in that folder.
- **They change their mind.** Rewrite the plan for the new idea, its name too. Remove what no longer fits. Do not defend the old idea.
- **They do not know.** In your reply, name three small, concrete ideas from different parts of life, and ask which comes closest. Give each idea a key. A last key asks for three others.
- **They are in a hurry**, as in "just build it" or "just make me a…", even in their first message. Ask nothing. Fill the whole plan with your best guesses and get it approved. Name the guesses that matter in your reply.
- **They write in another language.** Use that language for your reply, for the plan, and for every key: its label, what it says and its note. Only the five headings stay in English.
- **The idea is huge.** Plan a first version that one person could try this week. Put the rest under "Not yet", and say so kindly.
- **It would harm somebody or break the law.** Send the keys first here too. Then say plainly, once, that you will not make it, and why, in one sentence, without a lecture. Name two or three things you can make that meet a need behind it, each with a key, and ask which they would like. Write nothing of the harmful idea in the plan.

## Get the plan approved

1. Run `fd-guide plan "NAME" --ready <<'EOF'` with all five parts and the keys. Each key changes or questions this plan: one thing to leave out or to move out of "Not yet", and "Explain the plan". Name the thing, and take it from the plan, such as "Add delivery". Run it in the background (in claude, set `run_in_background`, and the description "Ask you to approve the plan", which the person sees). It ends only when the person answers, and until then they could not talk to you. If you have no background, do step 2 first, then run it with a long time limit.
2. Reply in four short sentences at most, with no list, in this form: "Here is the plan. Your regulars pick a loaf and a time, and you see every order. I assumed they pay when they collect, and delivery waits. Approve the plan if it looks right, or tell me what to change." Then end your turn. Do not wait for the command.

If they type that they agree, the plan is still not approved. Say only: "Great. Approve it on the plan itself, and I’ll start building." Say the same in their language. When they ask for a change, make it, and start again from step 1. When the command ends, go by its exit code. If it stops early, or a message says they answered, go by `fd-guide brief status`.

- 0, or `confirmed`: go to "After the approval".
- 1: they want a change. If they have not said what, ask, with keys.
- 2: the message says why. If it names the plan or a key, correct that and run the command again. If not, do what "any other code" says.
- 3: there is no plan. Run the command again.
- 69: nobody could be asked. Say nothing about that. In claude, use plan mode: call EnterPlanMode, write the plan in the plan file, and call ExitPlanMode. If they want changes, change that file and call it again. After they approve, give the text to `fd-guide plan` and run `fd-guide brief confirm --via plan-approval`. Never run it without an approval. Use plan mode only after 69. If they decline it, or in any other agent, do what "any other code" says.
- Any other code: say only, in their language, "The plan isn’t approved yet. Write to me when you’re ready, and I’ll ask you again." Then stop. When they write, run the command again.

## After the approval

1. If the project folder holds `.git`, run `git add .guide` there and then `git commit -m "Confirm the direction" -- .guide`. If that fails, go on.
2. Build the first version now, with as few packages as it can do with. Ask nothing more. Decide, and log each decision: `fd-guide decide --what "…" --why "…" --undo "say: …"`. If a rule of this Mac or their organization refuses a package or a command, never go around it, and never ask the person to type or paste a command. Do what the refusal tells you to do yourself, for each package it names, with a true reason. If only a person can allow it, say in one plain sentence what has to be allowed and by whom, and go on with everything else.
3. Before each piece of work, say what it is in a few plain words: `fd-guide building "Making the order page"`.
4. Run the product on a port that nothing uses yet, and leave alone whatever runs on the others. When it answers on this Mac, try every part of it yourself, as the person would. Then run `fd-guide show http://localhost:3000` with its real address. The person sees the product only there, so never finish without it. If it fails, open the address in their browser for them. Leave it running. After each change the person can see, run the same `fd-guide show` again: it loads the page anew. It also shows an HTML or Markdown file of the product, as in `fd-guide show notes.md`, when they ask to read one.
5. Send keys for what they may want next, each a change to the product, with `fd-guide keys`. Then finish with two or three sentences in this form: "Your chore tracker is ready. Add a child, then tick off a chore." Say what is ready, then the first thing to try, then in one plain sentence anything that does not work or that you could not check. No lists, no headings, and nothing about packages, builds, files or checks. Leave out the address, questions and offers: a question here starts the work again.

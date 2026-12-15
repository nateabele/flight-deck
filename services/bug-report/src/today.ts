// What this isolate already knows about today. Asking the ledger costs a Durable Object request, so
// once it has said that the day is over, a flood must not make the Worker ask again each time.

import { dayOf } from "./keys.ts";

/** Log lines are billed by the gigabyte, and a refusal costs a sender nothing to cause. */
const MAX_REFUSALS_LOGGED = 100;

class Today {
  readonly day: string;
  closed = false;
  /** At most a tenth as many networks as there are attempts in a day, and gone with the day. */
  readonly closedTo = new Set<string>();
  #refusals = 0;

  constructor(day: string) {
    this.day = day;
  }

  mayLogRefusal(): boolean {
    return this.#refusals++ < MAX_REFUSALS_LOGGED;
  }
}

let current = new Today("");

export function today(): Today {
  const day = dayOf(Date.now());
  if (current.day !== day) current = new Today(day);
  return current;
}

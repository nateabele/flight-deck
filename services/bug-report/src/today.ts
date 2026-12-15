// What this isolate already knows about today. Asking the ledger costs a Durable Object request, so
// once it has said that the day is over, a flood must not make the Worker ask again each time.

import { dayOf } from "./keys.ts";
import type { Closed } from "./ledger-book.ts";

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

function today(now: number): Today {
  const day = dayOf(now);
  if (current.day !== day) current = new Today(day);
  return current;
}

/** Keeps the ledger's answer, unless midnight passed on its way here: an answer about yesterday would
 *  otherwise close all of today for this isolate. */
export function remember(closed: Closed, network: string, now = Date.now()): void {
  const known = today(now);
  if (closed.day !== known.day) return;
  if (closed.to === "everyone") known.closed = true;
  else known.closedTo.add(network);
}

export function isClosedTo(network: string, now = Date.now()): boolean {
  const known = today(now);
  return known.closed || known.closedTo.has(network);
}

export const mayLogRefusal = (now = Date.now()): boolean => today(now).mayLogRefusal();

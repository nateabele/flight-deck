import type { EngineInterface, Register } from 'claude-code'

import { command as budgetCommand, register as budget } from './budget'
import { inTab } from './cli'
import { command as switchAccountCommand, register as switchAccount } from './switch-account'

type Command = Parameters<EngineInterface['command']['register']>[0]

// The plugin's one hooks module (hooks.json names exactly one, and a module hooks
// `session.start` once): each command lives in its own file, and is registered here only
// inside a Flight Deck tab, so a claude started anywhere else never offers a command that
// could do nothing.
//
// Each command registers on its own, and a refusal is logged rather than thrown: a throw here
// skips this whole hook, so one refused name (claude refuses a command that shares a name
// with one of this plugin's skills) used to cost every command and the rest of session.start.
export const register: Register = (on, options) => {
  on('session.start', async ($, e, next) => {
    if (await inTab($)) {
      for (const command of [switchAccountCommand, budgetCommand] satisfies Command[]) {
        try {
          await $.command.register(command)
        } catch (error) {
          await $.ui.log(`flight-deck: /${command.name} was not registered: ${String(error)}`)
        }
      }
    }
    return next(e)
  })

  switchAccount(on, options)
  budget(on, options)
}

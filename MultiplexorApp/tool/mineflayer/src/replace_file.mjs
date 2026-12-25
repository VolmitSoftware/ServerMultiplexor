import { rename } from 'node:fs/promises'
import { setTimeout as wait } from 'node:timers/promises'

// Windows refuses to replace a file while another program has it open.
const BUSY = new Set(['EPERM', 'EACCES', 'EBUSY'])

export async function replaceFile(temporary, file, { attempts = 40, waitMs = 25, move = rename } = {}) {
  for (let attempt = 1; ; attempt++) {
    try {
      return await move(temporary, file)
    } catch (error) {
      if (!BUSY.has(error.code) || attempt >= attempts) throw error
      await wait(waitMs)
    }
  }
}

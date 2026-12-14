import { atom, read, update } from 'claude-code'
import type { Register } from 'claude-code'
import type { ReviewState } from '../types'

const PANE = 'conveyor-review'
const isOn = atom({ plugin: 'conveyor', key: 'isOn' } as const, null as ReviewState)

async function flagPath($: any) {
  const home = (await $.env.get('USERPROFILE')) ?? (await $.env.get('HOME'))
  return `${home}/.conveyor2/review.on`
}

async function refresh($: any) {
  const v = await $.fs.exists(await flagPath($))
  await update($, isOn, () => v)
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    await $.command.register({ name: 'conveyor-review', description: 'Open the Conveyor code review toggle' })
    await refresh($)
    return next(e)
  })

  on('command.run', { command: 'conveyor-review' }, async $ => {
    await refresh($)
    await $.ui.open({ id: PANE, title: 'Conveyor review' })
    return { text: 'Conveyor review pane opened.' }
  })

  on('ui.render', { component: 'Pane', requestId: PANE }, async ($, e) => {
    const { Box, Text, Button } = $.ui.resolve(e)
    const on_ = await read($, isOn)
    const toggle = async () => {
      const p = await flagPath($)
      if (await $.fs.exists(p)) await $.fs.remove(p)
      else await $.fs.write(p, '')
      await refresh($)
      $.ui.toast(`Conveyor code review ${(await read($, isOn)) ? 'ON' : 'OFF'}`)
    }
    return (
      <Box flexDirection="column" gap={1}>
        <Text>Code review: <Text bold>{on_ === null ? '…' : on_ ? 'ON' : 'OFF'}</Text></Text>
        <Text dimColor>Applies to new Conveyor runs on this device.</Text>
        <Button variant="primary" onPress={toggle}>{on_ ? 'Turn review off' : 'Turn review on'}</Button>
        <Button onPress={() => refresh($)}>Refresh</Button>
      </Box>
    )
  })
}

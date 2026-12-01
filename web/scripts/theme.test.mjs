import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import test from 'node:test'
import { runInNewContext } from 'node:vm'

const html = readFileSync(new URL('../index.html', import.meta.url), 'utf8')
const boot = html.match(/<script>([\s\S]*?)<\/script>/)[1]

test('the first paint uses the saved Pact theme or resolves the system preference', () => {
  for (const [saved, system, preference, theme] of [
    ['dark', 'light', 'dark', 'dark'],
    ['light', 'dark', 'light', 'light'],
    [null, 'dark', 'system', 'dark'],
    ['unknown', 'light', 'system', 'light'],
    [new Error('Storage is disabled'), 'dark', 'system', 'dark'],
  ]) {
    const root = { dataset: {}, style: {} }
    runInNewContext(boot, {
      document: { documentElement: root },
      localStorage: { getItem(key) {
        assert.equal(key, 'pact-theme')
        if (saved instanceof Error) throw saved
        return saved
      } },
      matchMedia: () => ({ matches: system === 'dark' }),
    })
    assert.deepEqual(root.dataset, { themePref: preference, theme })
    assert.equal(root.style.colorScheme, theme)
  }
})

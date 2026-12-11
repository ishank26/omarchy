#!/bin/bash

# Typo tolerance in the launcher's search, with nothing installed and no
# lumen-search involved: the pure-JS tiers in MenuModel.js and AppSearch.js.
#
# Two things are pinned here. A guess must never outrank a match the user
# actually typed, whatever fields that match is spread across; and the guess
# itself must stay tight enough that an unrelated row cannot ride into the
# results on a couple of letters that happen to sit in order.

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

run_node_test <<'JS'
const fs = require('fs')
const menu = requireFromRoot('shell/plugins/menu/MenuModel.js')
const search = requireFromRoot('shell/services/AppSearch.js')

// --- the shared matcher is one matcher, not two --------------------------
// QML loads each of these files as a JS library of its own, so neither can
// import the other. The core is duplicated between them on purpose; this is
// what stops the copies drifting, and it is the only reason the duplication is
// allowed to exist.
const shared = (rel) => {
  const text = fs.readFileSync(path.join(root, rel), 'utf8')
  const begin = text.indexOf('// BEGIN SHARED FUZZY CORE')
  const end = text.indexOf('// END SHARED FUZZY CORE')
  assert(begin >= 0 && end > begin, `${rel} carries the shared fuzzy core between its markers`)
  return text.slice(begin, end + '// END SHARED FUZZY CORE'.length)
}
const menuCore = shared('shell/plugins/menu/MenuModel.js')
const appCore = shared('shell/services/AppSearch.js')
assertEqual(appCore, menuCore, 'the fuzzy core in AppSearch.js is identical to the one in MenuModel.js')
assert(/function boundedDistance\(/.test(menuCore) && /function subsequenceMatchesText\(/.test(menuCore),
  'the shared core is the edit-distance and subsequence matchers themselves')

// --- one matcher, whatever the entry shape -------------------------------
// MenuModel sees menu rows, AppSearch sees desktop entries; both read the same
// primitives out of the shared core.
assertEqual(menu.boundedDistance('firefx', 'firefox', 2), 1, 'bounded edit distance counts one edit')
assertEqual(menu.boundedDistance('contact', 'calculator', 2), 3, 'bounded edit distance gives up past its budget')
assertEqual(search.boundedDistance('contact', 'calculator', 2), menu.boundedDistance('contact', 'calculator', 2),
  'both callers get the same distance')

// --- typo tolerance in the menu -----------------------------------------
// mergeMenuSources supplies the row order searchScore ties break on.
const merged = menu.mergeMenuSources([
  menu.normalizeItem('install.browser.firefox', { label: 'Firefox', action: 'install-firefox' }),
  menu.normalizeItem('install.browser.firefx', { label: 'Firefx', action: 'install-firefx' }),
  menu.normalizeItem('setup', { label: 'Setup', aliases: ['settings'] }),
  menu.normalizeItem('system.power', { label: 'Power', action: 'power' })
], [])
const items = merged.items

const fuzzy = menu.searchScore(items, items['install.browser.firefox'], 'firefx')
const literal = menu.searchScore(items, items['install.browser.firefx'], 'firefx')
assert(menu.matchesQuery(items['install.browser.firefox'], 'firefx', true), 'menu finds Firefox for firefx')
assert(menu.matchesQuery(items.setup, 'setings', true), 'menu finds Settings for setings')
assert(literal < fuzzy, 'a literal hit still beats the typo it corrects', `${literal} vs ${fuzzy}`)
assert(fuzzy / 10000000 > 60, 'a typo scores below every literal tier', String(fuzzy / 10000000))
assert(!menu.matchesQuery(items.setup, '"setings"', true), 'a quoted phrase is never typo-corrected')
assert(!menu.matchesQuery(items['system.power'], 'setings', true), 'an unrelated row is still not a typo match')
assertEqual(menu.fuzzyMatchKind(items['install.browser.firefox'], 'firefx'), 'typo', 'firefx is a one-edit typo of firefox')

// --- a multi-field literal match outranks a typo -------------------------
// The regression this file exists for: "roof invoice" is spelled out across a
// row's label and description, while a single row whose label is one edit away
// from it ("Roofs Invoce") is a guess. The guess used to win on score alone,
// because the multi-field match fell through every literal tier and landed in
// the no-match default above both fuzzy ones.
const quoted = menu.mergeMenuSources([
  menu.normalizeItem('install.quote.roof', {
    label: 'Roof',
    description: 'Every invoice and purchase order we raise'
  }),
  menu.normalizeItem('install.quote.roofs-invoce', {
    label: 'Roofs Invoce',
    description: 'roofing'
  }),
  menu.normalizeItem('install.service.microsoft', { label: 'Microsoft', action: 'install-microsoft' }),
  menu.normalizeItem('install.quote.app', { label: 'Roof', description: 'invoice', action: 'run-app' })
], [])
const quoteItems = quoted.items
const multiField = menu.searchScore(quoteItems, quoteItems['install.quote.roof'], 'roof invoice')
const typoRow = menu.searchScore(quoteItems, quoteItems['install.quote.roofs-invoce'], 'roof invoice')
assert(menu.matchesQuery(quoteItems['install.quote.roof'], 'roof invoice', true),
  'a query spread across a label and a description still matches')
assert(menu.termsMatchLiteral(quoteItems['install.quote.roof'], 'roof invoice'),
  'the multi-field row is recognised as a literal match')
assert(multiField < typoRow,
  'a multi-field literal match outranks the typo that looks like it', `${multiField} vs ${typoRow}`)
assert(Math.floor(multiField / 10000000) === 65, 'the multi-field tier is a literal tier', String(multiField / 10000000))
assert(Math.floor(typoRow / 10000000) === 67, 'the typo tier still sits above every literal one', String(typoRow / 10000000))
// And every other literal tier, however the app and importance shifts move it.
const appMultiField = menu.searchScore(quoteItems, quoteItems['install.quote.app'], 'roof invoice')
assert(appMultiField < typoRow, 'an app row on a multi-field literal still beats the typo', `${appMultiField} vs ${typoRow}`)

// --- the loose subsequence stays tight -----------------------------------
// "roof" sits in order inside "Microsoft" (micR-Os-Of-t). It is not a match:
// the guess has to start where a word starts, and run to that word's end.
assert(!menu.matchesQuery(quoteItems['install.service.microsoft'], 'roof', true),
  'Microsoft is not a loose subsequence match for roof')
assert(!menu.subsequenceMatchesText('roof', 'Microsoft'), 'a mid-word letter run is not a subsequence match')
assert(!menu.fuzzyMatchKind(quoteItems['install.service.microsoft'], 'roof'), 'no guess is offered for Microsoft on roof')
// The ones an abbreviation is for still match.
assert(menu.subsequenceMatchesText('ffx', 'Firefox'), 'ffx is a subsequence of Firefox')
assert(menu.subsequenceMatchesText('vsc', 'Visual Studio Code'), 'vsc is an acronym of Visual Studio Code')
assert(!menu.subsequenceMatchesText('roof', 'Microsoft'), 'nothing mid-word matches')
assert(!menu.subsequenceMatchesText('zzz', 'Firefox'), 'an unrelated term matches nothing')
assert(!menu.subsequenceMatchesText('ff', 'Firefox'), 'a two-letter term is never guessed at')

// --- typo tolerance in the launcher's app list ---------------------------
const apps = [
  { name: 'Firefox', id: 'firefox.desktop', keywords: ['browser', 'web'] },
  { name: 'Firefx', id: 'firefx.desktop' },
  { name: 'Files', id: 'org.gnome.Nautilus.desktop' },
  { name: 'Settings', id: 'org.gnome.Settings.desktop' },
  { name: 'Calculator', id: 'org.gnome.Calculator.desktop', genericName: 'Calculator', comment: 'Perform arithmetic, scientific or financial calculations', keywords: ['calculation', 'arithmetic', 'scientific', 'financial'] }
]

const typoHits = search.sortedEntries(apps, 'firefx').map(row => search.entryName(row.entry))
assertEqual(typoHits[0], 'Firefx', 'a literal app match outranks the typo it corrects')
assert(typoHits.indexOf('Firefox') > 0, 'Firefox is still found for firefx, below the literal hit')
assertEqual(search.sortedEntries(apps, 'setings').map(row => search.entryName(row.entry))[0], 'Settings', 'the launcher finds Settings for setings')
assertEqual(search.sortedEntries(apps, '"firefx"').length, 0, 'a quoted app query is never typo-corrected')
assert(search.fuzzyScore(apps[4], 'contact') < 0, 'a typo tier does not match an unrelated app')
assert(search.fuzzyTypoScore(apps[0], 'firefx') < search.fuzzyScore({ name: 'Firefx', id: 'firefx.desktop' }, 'firefx'), 'a typo scores below every literal tier')
JS

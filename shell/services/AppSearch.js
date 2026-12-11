function entryName(entry) {
  return String((entry && entry.name) || (entry && entry.id) || "")
}

function entrySubtext(entry) {
  return String((entry && entry.genericName) || "")
}

function entrySortKey(entry) {
  return entryName(entry).toLowerCase()
}

function keywordText(entry) {
  try {
    if (entry && entry.keywords && typeof entry.keywords.join === "function") return entry.keywords.join(" ")
  } catch (e) {
  }
  return ""
}

function entrySearchText(entry) {
  if (!entry) return ""
  return [entry.name, entry.genericName, entry.comment, keywordText(entry), entry.id].join(" ").toLowerCase()
}

function wordText(value) {
  return String(value || "")
    .replace(/([a-z0-9])([A-Z])/g, "$1 $2")
    .replace(/[._:/\\-]+/g, " ")
    .toLowerCase()
}

function words(value) {
  var values = wordText(value).split(/[^a-z0-9]+/)
  var result = []
  for (var i = 0; i < values.length; i++) {
    if (values[i]) result.push(values[i])
  }
  return result
}

function entryAcronym(entry) {
  var values = words([entry && entry.name, entry && entry.genericName, keywordText(entry), entry && entry.id].join(" "))
  var result = ""
  for (var i = 0; i < values.length; i++) result += values[i].charAt(0)
  return result
}

function termMatches(entry, term) {
  if (!term) return true

  var name = entryName(entry).toLowerCase()
  var id = String((entry && entry.id) || "").toLowerCase()
  var haystack = entrySearchText(entry)

  if (name.indexOf(term) >= 0) return true
  if (id.indexOf(term) >= 0) return true
  if (haystack.indexOf(term) >= 0) return true

  return term.length <= 5 && entryAcronym(entry).indexOf(term) >= 0
}

// ------------------------------------------------------------------- typos
//
// "firefx" has to find Firefox and "setings" Settings, but a guess must never
// outrank something the user actually typed. So the typo tiers score below
// every literal one in fuzzyScore (whose lowest literal score is 4000 minus a
// name's length, and whose highest is 10000), which keeps the direct, id,
// haystack and acronym matches above them however the list is sorted. The two
// matchers themselves are shared, byte for byte, with
// shell/plugins/menu/MenuModel.js: QML loads each file as a JS library of its
// own, so test/shell.d/menu-typo-test.sh is what holds the two together.
var TYPO_SCORE_CEILING = 2000

// BEGIN SHARED FUZZY CORE
// Bounded Levenshtein: how many single-character edits (insert, delete,
// substitute) turn `a` into `b`, or `max + 1` once that many is exceeded. The
// early exit keeps a whole-list scan cheap, and the length check is what stops
// a short word from "matching" an unrelated long one.
function boundedDistance(a, b, max) {
  var left = String(a || "")
  var right = String(b || "")
  if (left === right) return 0
  if (left.length > right.length) { var swap = left; left = right; right = swap }
  if (right.length - left.length > max) return max + 1
  if (left.length === 0) return right.length

  var previous = []
  var current = []
  var i, j
  for (j = 0; j <= right.length; j++) previous[j] = j

  for (i = 1; i <= left.length; i++) {
    current[0] = i
    var best = current[0]
    for (j = 1; j <= right.length; j++) {
      var cost = left.charAt(i - 1) === right.charAt(j - 1) ? 0 : 1
      current[j] = Math.min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
      if (current[j] < best) best = current[j]
    }
    // Every later row can only be this bad or worse, so give up now.
    if (best > max) return max + 1
    var row = previous
    previous = current
    current = row
  }

  return previous[right.length]
}

// How many edits a term of this length may be off by. Two for a long word
// ("setings" -> settings is one, but real typos on long words are often two),
// one for a short one, where two edits would match half the list.
function typoBudget(term) {
  var length = String(term || "").length
  if (length < 3) return 0
  return length >= 7 ? 2 : 1
}

// "firefx" for firefox, "setings" for settings: the term is a near miss of a
// single word, sharing its first letter so an interior edit cannot turn one
// word into a different one that starts elsewhere.
function typoMatchesText(term, text) {
  var budget = typoBudget(term)
  if (!budget) return false

  var words = String(text || "").toLowerCase().split(/\s+/)
  for (var i = 0; i < words.length; i++) {
    var word = words[i]
    if (!word || word.length < 3) continue
    if (word.charAt(0) !== term.charAt(0)) continue
    if (Math.abs(word.length - term.length) > budget) continue
    if (boundedDistance(term, word, budget) <= budget) return true
  }
  return false
}

// The weaker guess: the term's letters appear in order from the start of a word
// ("ffx" -> Firefox), or start successive words as an acronym does ("vsc" ->
// Visual Studio Code). Anchoring on a word start is what keeps "roof" out of
// "Microsoft", where the letters merely happen to sit in order mid-word, and
// the in-word match has to run to the end of that word so a stray letter
// sequence cannot claim half of it.
function subsequenceMatchesText(term, text) {
  if (term.length < 3) return false

  var words = String(text || "").toLowerCase().split(/\s+/)
  var acronym = ""
  for (var i = 0; i < words.length; i++) {
    var word = words[i]
    if (!word) continue
    acronym += word.charAt(0)

    if (word.length < term.length || word.charAt(0) !== term.charAt(0)) continue
    var at = 0
    var matched = 1
    for (var j = 1; j < term.length; j++) {
      at = word.indexOf(term.charAt(j), at + 1)
      if (at < 0) break
      matched += 1
    }
    if (matched === term.length && at >= word.length - 2) return true
  }

  return acronym.indexOf(term) >= 0
}
// END SHARED FUZZY CORE

// A score for a query no literal tier matched, or -1 when nothing is close. A
// quoted query is a phrase the user spelled out on purpose, so it is never
// guessed at.
function fuzzyTypoScore(entry, query) {
  var needle = String(query || "").trim().toLowerCase()
  if (!needle || needle.indexOf("\"") >= 0) return -1

  var terms = needle.split(/\s+/)
  var text = entrySearchText(entry)
  var distance = 0
  var subsequence = false

  for (var i = 0; i < terms.length; i++) {
    var term = terms[i]
    if (!term) continue
    if (typoMatchesText(term, text)) {
      distance += 1
      continue
    }
    if (!subsequenceMatchesText(term, text)) return -1
    subsequence = true
  }

  var name = entryName(entry).toLowerCase()
  var score = TYPO_SCORE_CEILING - distance * 150 - Math.min(500, name.length)
  if (subsequence) score -= 250
  return Math.max(1, score)
}

function allTermsMatch(entry, query) {
  var terms = String(query || "").toLowerCase().trim().split(/\s+/)
  for (var i = 0; i < terms.length; i++) {
    if (terms[i] && !termMatches(entry, terms[i])) return false
  }
  return true
}

function fuzzyScore(entry, query) {
  var q = String(query || "").trim().toLowerCase()
  if (!q) return 0
  if (!allTermsMatch(entry, q)) return fuzzyTypoScore(entry, q)

  var name = entryName(entry).toLowerCase()
  var id = String((entry && entry.id) || "").toLowerCase()
  var haystack = entrySearchText(entry)
  var directName = name.indexOf(q)
  var directId = id.indexOf(q)
  if (directName === 0) return 10000 - name.length
  if (directId === 0) return 9500 - id.length
  if (directName > 0) return 8000 - directName * 10 - name.length
  if (directId > 0) return 7600 - directId * 10 - id.length

  var hayIndex = haystack.indexOf(q)
  if (hayIndex >= 0) return 6000 - hayIndex

  var acronym = entryAcronym(entry)
  var acronymIndex = acronym.indexOf(q)
  if (acronymIndex === 0) return 5000 - acronym.length
  if (acronymIndex > 0) return 4600 - acronymIndex * 10 - acronym.length

  return 4000 - name.length
}

function sortedEntries(values, query, hiddenCallback) {
  var q = String(query || "").trim()
  var rows = []

  for (var i = 0; i < values.length; i++) {
    var entry = values[i]
    if (!entry || entry.noDisplay) continue
    if (hiddenCallback && hiddenCallback(entry)) continue
    var name = entryName(entry)
    if (!name) continue
    var score = fuzzyScore(entry, q)
    if (score < 0) continue
    rows.push({ entry: entry, score: score, key: entrySortKey(entry), name: name.toLowerCase() })
  }

  rows.sort(function(a, b) {
    if (q && a.score !== b.score) return b.score - a.score
    if (a.key < b.key) return -1
    if (a.key > b.key) return 1
    if (a.name < b.name) return -1
    if (a.name > b.name) return 1
    return 0
  })

  return rows
}

if (typeof module !== "undefined") {
  module.exports = {
    entryName: entryName,
    entrySubtext: entrySubtext,
    entrySortKey: entrySortKey,
    entrySearchText: entrySearchText,
    entryAcronym: entryAcronym,
    fuzzyScore: fuzzyScore,
    fuzzyTypoScore: fuzzyTypoScore,
    boundedDistance: boundedDistance,
    sortedEntries: sortedEntries
  }
}

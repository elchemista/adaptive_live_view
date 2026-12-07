// Applies patches computed by AdaptiveLiveView.Patch (Elixir) with the browser
// runtime and checks that each result equals the expected new state.
import { readFileSync } from "node:fs"
import { isDeepStrictEqual } from "node:util"
import { __internals__ } from "../../priv/static/adaptive_live_view.js"

const cases = JSON.parse(readFileSync(process.argv[2], "utf8"))
let failures = 0
for (const [index, { old, new: expected, ops }] of cases.entries()) {
  try {
    const actual = __internals__.applyPatch(old, ops)
    if (!isDeepStrictEqual(actual, expected)) throw new Error("result differs")
  } catch (error) {
    if (++failures <= 3) console.error(`case ${index}: ${error.message}\n${JSON.stringify({ old, expected, ops })}`)
  }
}
console.log(`${cases.length - failures}/${cases.length} patches reproduce the new state`)
process.exit(failures ? 1 : 0)

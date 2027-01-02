# JavaScript and Lua 5.4 side by side

The API a JavaScript step and a Lua 5.4 step give a script, row by row,
for an author (or an agent) moving a script from one to the other. Both
run on this framework, so what a host call does (the store, variables,
`pipeline.call`, `log`) is the same in both; what differs is how each
language spells it and answers it. Each language's own page has the
details: [JavaScript](plugin-javascript.md), [Lua 5.4](plugin-lua54.md).

Each name in backquotes in a language's column is checked by that
plugin's tests to exist in its guest (`docs_parity_test.exs`). A dash is
a thing the language does not have.

| What | JavaScript | Lua 5.4 |
|---|---|---|
| The request, the response | `req`, `res` (`null` on a request step) | `req`, `res` (`nil` on a request step) |
| Variables, steps, inputs, context, the error handled | `vars`, `steps`, `input`, `context`, `err` | `vars`, `steps`, `input`, `context`, `err` |
| Named values for the To rows | `outputs`, an object; anything else is `invalid_result` | `outputs`, a table of names; anything else is `invalid_result` |
| The body | `req.body`, read on first use; `null` on a head-only step | `req.body`, read on first use; `nil` on a head-only step |
| A body with its content type | return `{ body, contentType }` | return `body, content_type` |
| Stream an array's elements as the body arrives | - | `each`, `head`, `tail` and a `stream` line, in Stream mode |
| Leave the target as it was | return nothing, `undefined` or `null` | return nothing or `nil` |
| JSON | `JSON.parse`, `JSON.stringify` | `json.decode`, `json.encode` |
| JSON null | `null` | `json.null` |
| JSON object and array helpers | - | `obj`, `arr`, `blank`, `omit_blank`, `map`, `merge` |
| Read a stored value | `store.get`: the value, or the fallback (`null` without one) | `store.get`: the value, or the fallback (`nil` without one) |
| Write a value | `store.put`: `true`; `false` when `if_absent` found the key | `store.put`: `true`; `false, "store_key_exists"` when `if_absent` found the key |
| Update a value | `store.update`: the new value; `undefined` when the key is missing and not created | `store.update`: the new value; `false, "store_key_not_found"` when the key is missing and not created |
| Delete, list | `store.delete`: whether deleted; `store.list`: `{ entries, more }` | `store.delete`: whether deleted; `store.list`: `entries, more` |
| Tenant variables | `tenant.var`, `tenant.secret` (the reference, never the value) | `tenant.var`, `tenant.secret` (the reference, never the value) |
| Call a pipeline | `pipeline.call`: its result; `req`, `res` and `vars` are then the callee's | `pipeline.call`: its result; `req`, `res` and `vars` are then the callee's |
| Fail the step on purpose | `fail`: type `a-z 0-9 _ -`, status 100 to 599 or none, else `script_error` | `fail`: type `a-z 0-9 _ -`, status 100 to 599 or `nil`, else `script_error` |
| Catch a failure | `try`/`catch`, `e.type`, `e.message` | `pcall`, `e.type`, `e.message` |
| Write to the proxy's log | `log`, `console.log` (at most 50 lines a run) | `log` (at most 50 lines a run) |
| The time | `Date` (in UTC) | `now`, `time.add` |
| Random values | `Math.random` | `uuid`, `random.int`, `random.string`, `random.pick`, `math.random` |
| Not there yet | `uuid`, `now`, `xml`, `resources.*`, `req.json` | `os.date`, `os.time`, `xml`, `resources.*`, `req.json` |

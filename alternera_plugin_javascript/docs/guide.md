A javascript step runs "source", a JavaScript function body (at most
64 KiB), on its side's body or head; "direction" is request or response
as for script. `return` gives the result: a string for a body, header or
query target (JSON.stringify for JSON), `{ body, contentType }` to set
the content type too, any JSON value for a variable target; nothing,
undefined or null leaves the target as it was. "targets" and "outputs"
rows work as script's; the script sets `outputs.name = value`.

Globals: req, res, vars, steps, input, context, err, outputs; functions
store.get/put/update/delete/list (put answers false when if_absent
found the key, update undefined when the key is missing and not created,
list { entries, more }), tenant.var, tenant.secret, pipeline.call(name,
inputs) (req, res and vars are the callee's after it), fail(type,
message, status) (type a-z 0-9 _ -, status 100 to 599, else
script_error), log(...). outputs must stay an object of JSON values, or
the run fails invalid_result. Everything is synchronous: no import,
await, timers or network. There is no xml, uuid, now, seeded random,
resources.* or req.json. The framework's docs/languages.md sets this
API beside Lua 5.4's, row by row.

"reads_body" (default true) holds the body; false runs on the head and
req.body/res.body are null. "memory_limit" is {"mode": "flat", "mib":
4} (the default, a JSON body up to about 300 KB) or {"mode": "body",
"factor": 12} for larger or varying bodies. A syntax error refuses the
save with its line. Prefer script unless the user asks for
JavaScript: it streams large arrays and costs less per call.

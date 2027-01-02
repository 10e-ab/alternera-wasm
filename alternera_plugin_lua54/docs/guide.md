A lua54 step runs "source", a Lua 5.4 chunk (at most 64 KiB), on its
side's body or head; "direction" is request or response as for script.
`return` gives the result: a string for a body, header or query target
(json.encode for JSON), a second value to set the content type
(`return body, "text/csv"`), any JSON value for a variable target;
nothing or nil leaves the target as it was. "targets" and "outputs" rows
work as script's; the script sets `outputs.name = value`.

The API is script's, less what is listed missing below: req, res,
vars, steps, input, context, err,
outputs; json.decode/encode, json.null, obj, arr, blank, omit_blank,
map, merge; store.get/put/update/delete/list, tenant.var,
tenant.secret, pipeline.call(name, inputs), fail(type, message,
status), now, time.add, uuid, random.int/string/pick, and log(...).
A table written with fixed names, { id = x, ["ship-to"] = y, note = nil },
keeps the written order in JSON and writes a name whose value is nil as
null; note = omit_blank(v) leaves the name out instead. A computed or
repeated key or a list item in the braces loses both (keys sorted, nils
dropped): use obj(...) there, or add the computed key afterwards. A nil
outputs.name or pipeline.call input is not given.
Numbers print as Lua 5.4 prints them (tostring(1e15) is "1e+15");
json.encode writes them as script does. pcall catches fail and store
errors, as a table with type and message. There is no resources.*
(no resource lookups), no req.json or res.json (decode the body with
json.decode), no req.allowed_methods, no os (os.date, os.time),
random.seed or xml.
fail takes a type of a-z 0-9 _ - and a status of 100 to 599 or nil,
else the step fails script_error. The framework's docs/languages.md sets
this API beside JavaScript's, row by row.

"mode" is "full_body" or "stream" (absent, the source's: stream when it
defines each). In stream the script defines each(item), called per element
of a JSON array as the body arrives, and may have one line with literal
values, stream { from = "$.data.rows", as = "lines", omit_nulls =
"objects", omit_empty = true }, and for an array inside the body head(h)
and tail(t, stats, h), all as script's. The script starts again with every
part of the body: nothing each changes outside itself lasts (count with
tail's stats), the top level and head read the same values each time, and
what they read is at most 1 MiB. No req.body/res.body, no pipeline.call,
no "targets", no "reads_body" in stream.

"reads_body" (default true) holds the body; false runs on the head and
req.body/res.body are nil. "memory_limit" is {"mode": "flat", "mib": 4}
(the default, a JSON body up to about 300 KB) or {"mode": "body",
"factor": 12} for larger or varying bodies. A syntax error refuses the
save with its line. Prefer script unless the user asks for Lua 5.4 or
needs goto or Lua 5.4's number text: script has
xml (streamed too) and dates.

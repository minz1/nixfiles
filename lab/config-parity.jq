def diff($path; $production; $lab):
  if $production == $lab then empty
  elif $path == ["brokerConfig", "targets"] and ($production | type) == "array" and ($lab | type) == "array"
    and ($production | length) == ($lab | length) then
    range($production | length) as $i | diff($path; $production[$i]; $lab[$i])
  elif ($production | type) == "object" and ($lab | type) == "object" then
    ($production + $lab | keys[]) as $key
    | ($path + [$key]) as $here
    | if ($lab | has($key) | not) then { path: $here, side: "production", text: "only in production" }
      elif ($production | has($key) | not) then { path: $here, side: "lab", text: "only in lab" }
      else diff($here; $production[$key]; $lab[$key]) end
  else {
    path: $path,
    side: "both",
    text: "\($production | tojson) in production, \($lab | tojson) in the lab"
  } end;

def show: "\(.path | join(".")) (\(.side))";
def among($list): . as $one | any($list[]; .path == $one.path and .side == $one.side);
def one_object($side): if length == 1 and (.[0] | type) == "object" then .[0]
  else error("the \($side) configuration isn't one JSON object") end;

($production | one_object("production")) as $real
| ($lab | one_object("lab")) as $changed
| [diff(["brokerConfig"]; $real; $changed)] as $found
| ($found[] | select(among($allowed) | not) | "\($name): \(show) differs: \(.text)"),
  ($allowed[] | select(among($found) | not)
    | "\($name): \(show) is on the list of allowed differences but doesn't differ")

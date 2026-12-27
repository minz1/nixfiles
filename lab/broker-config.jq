def expect($path; $want):
  getpath($path) as $got
  | if any($want[]; . == $got) then empty
    else "\($path | join(".")) is \($got | tojson), want \($want | map(tojson) | join(" or "))" end;

expect(["ui_tls", "roots_file"]; [$roots]),
expect(["ui_tls", "issuer_organization"]; ["Let's Encrypt"]),
expect(["heartbeat_seconds"]; [null, 0, 300]),
expect(["dev_executors"]; [null]),
(if $rollout < 2 then
  expect(["passkeys"]; [[]]),
  expect(["passkey_policy"]; [null])
else empty end),
(if $rollout < 3 then
  expect(["api_listener"]; [null, false]),
  ((keys - ["api_listener", "heartbeat_seconds", "ntfy", "oidc", "passkey_policy", "passkeys", "state_dir", "ui_tls"])[]
    | "unknown field \(.) before phase 3")
else empty end),
(if $rollout < 7 then
  expect(["secrets"]; [null])
else empty end),
(if $rollout < 6 then
  expect(["releases"]; [null]),
  expect(["sensitive_paths"]; [null, []])
else empty end),
(if $rollout < 5 then
  expect(["unit_actions"]; [null, []]),
  expect(["leases"]; [null])
else empty end),
(if $rollout < 4 then
  expect(["ssh_ca"]; [null]),
  expect(["evidence"]; [null]),
  expect(["targets"]; [null, []])
else empty end)

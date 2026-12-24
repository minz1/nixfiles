{{- $t := .Token -}}
{{- $b := $t.broker -}}
{{- $s := $t.step.ssh -}}
{{- if ne .Type "user" }}{{ fail "user certificates only" }}{{ end -}}
{{- if not (regexMatch "^req_[0-9a-hjkmnp-tv-z]{26}$" $b.request) }}{{ fail "bad request id" }}{{ end -}}
{{- if not (regexMatch "^[0-9a-f]{64}$" $b.chain) }}{{ fail "bad chain head" }}{{ end -}}
{{- if or (ne $t.sub $b.request) (ne .KeyID $b.request) }}{{ fail "key id is not the request id" }}{{ end -}}
{{- if ne (toString $s.validBefore) "5m" }}{{ fail "validity must be 5m" }}{{ end -}}
{{- if $s.validAfter }}{{ fail "validAfter not allowed" }}{{ end -}}
{{- if not (has $b.profile (list @profiles@)) }}{{ fail "unknown profile" }}{{ end -}}
{{- if not (has $b.host (list @brokeredHosts@)) }}{{ fail "host not brokered" }}{{ end -}}
{{- if ne (len .Principals) 1 }}{{ fail "exactly one principal" }}{{ end -}}
{{- if ne (index .Principals 0) (printf "broker-%s-%s" $b.profile $b.host) }}{{ fail "principal mismatch" }}{{ end -}}
{{- $lxc := "" -}}
{{- if has $b.host (list @containerHosts@) }}{{ $lxc = "(-lxc)?" }}{{ end -}}
{{- $sys := printf "/nix/store/[0-9a-df-np-sv-z]{32}-nixos-system-%s%s-[0-9][a-z0-9.]*" $b.host $lxc -}}
{{- $act := and @allowActivate@ (regexMatch (printf "^activate %s %s [0-9a-f]{64}$" $sys $sys) $b.command) -}}
{{- $fin := or (eq $b.command "status") (and @allowActivate@ (eq $b.command "confirm")) -}}
{{- $ops := and @allowOps@ (regexMatch "^unit-(start|restart) [a-z0-9][a-z0-9@.-]*\\.service$" $b.command) -}}
{{- if and (eq $b.profile "deploy") (not (or $act $fin)) }}{{ fail "bad deploy command" }}{{ end -}}
{{- if and (eq $b.profile "ops") (not $ops) }}{{ fail "bad ops command" }}{{ end -}}
{{- $src := @bridgeSource@ -}}
{{- if has $b.host (list @routedHosts@) }}{{ $src = @routedSource@ }}{{ end -}}
{
  "type": "user",
  "keyId": {{ toJson $b.request }},
  "principals": {{ toJson .Principals }},
  "extensions": {},
  "criticalOptions": {
    "force-command": {{ toJson (printf "broker-gate %s %s" $b.request $b.command) }},
    "source-address": {{ toJson $src }}
  }
}

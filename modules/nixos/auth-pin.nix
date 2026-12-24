{ endpoints, topology, ... }:

{
  networking.extraHosts = "${endpoints.authentik-oidc.ip}  ${topology.contracts.publicHosts.auth}\n";
}

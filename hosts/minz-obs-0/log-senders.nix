{ lib, topology }: lib.attrNames (lib.filterAttrs (_: n: n.kind != "device") topology.nodes)

{ lib }:

let
  utils = import ./utils.nix { inherit lib; };
  inherit (utils) readStringList sortNames;

  dropUntil =
    target: values:
    if values == [ ] || lib.head values == target then values else dropUntil target (lib.tail values);

  # 归并两个升序列表，结果保持升序。Kahn 每轮只把少量新就绪节点并入有序 frontier，
  # 用线性归并替代整表重排序。
  mergeSorted =
    left: right:
    if left == [ ] then
      right
    else if right == [ ] then
      left
    else if lib.head left < lib.head right then
      [ (lib.head left) ] ++ mergeSorted (lib.tail left) right
    else
      [ (lib.head right) ] ++ mergeSorted left (lib.tail right);

  readGroupMembers =
    {
      name,
      value,
      side,
    }:
    if name == "" then
      throw "moduleGroups: name must be a non-empty string"
    else if builtins.isList value then
      let
        members = readStringList {
          field = "moduleGroups.${name}";
          source = "mkFlake";
          inherit value;
        };
      in
      if members == [ ] then throw "moduleGroups.${name} must not be empty" else members
    else if builtins.isAttrs value then
      let
        supportedFieldsSet = {
          common = true;
          nixos = true;
          home = true;
        };
        unknownFields = lib.filter (field: !builtins.hasAttr field supportedFieldsSet) (
          builtins.attrNames value
        );
        common = readStringList {
          field = "moduleGroups.${name}.common";
          source = "mkFlake";
          value = value.common or [ ];
        };
        nixos = readStringList {
          field = "moduleGroups.${name}.nixos";
          source = "mkFlake";
          value = value.nixos or [ ];
        };
        home = readStringList {
          field = "moduleGroups.${name}.home";
          source = "mkFlake";
          value = value.home or [ ];
        };
        allMembers = lib.unique (common ++ nixos ++ home);
        sideMembers = if side == "nixos" then nixos else home;
      in
      if unknownFields != [ ] then
        throw "moduleGroups.${name} contains unsupported fields: ${lib.concatStringsSep ", " unknownFields}"
      else if allMembers == [ ] then
        throw "moduleGroups.${name} must not be empty"
      else
        lib.unique (common ++ sideMembers)
    else
      throw ''
        invalid module group definition

        moduleGroups.${name} must be either a list of strings or an attrset with common/nixos/home fields
      '';

  topologicalOrder =
    {
      nodes,
      enabled,
      side,
    }:
    let
      enabledNames = sortNames (lib.unique enabled);
      enabledSet = lib.genAttrs enabledNames (_: true);
      dependencies = builtins.listToAttrs (
        map (
          name:
          lib.nameValuePair name (
            lib.filter (dependency: builtins.hasAttr dependency enabledSet) nodes.${name}.orderAfter
          )
        ) enabledNames
      );
      dependentPairs = lib.concatMap (
        name: map (dependency: { inherit name dependency; }) dependencies.${name}
      ) enabledNames;
      dependents = lib.mapAttrs (_: pairs: sortNames (map (pair: pair.name) pairs)) (
        lib.groupBy (pair: pair.dependency) dependentPairs
      );
      initialIndegree = builtins.listToAttrs (
        map (name: lib.nameValuePair name (builtins.length dependencies.${name})) enabledNames
      );
      initialReady = lib.filter (name: initialIndegree.${name} == 0) enabledNames;

      findCycle =
        indegree:
        let
          remaining = lib.filter (name: indegree.${name} > 0) enabledNames;
          remainingSet = lib.genAttrs remaining (_: true);
          follow =
            current: path:
            if builtins.elem current path then
              (dropUntil current path) ++ [ current ]
            else
              let
                candidates = sortNames (
                  lib.filter (name: builtins.hasAttr name remainingSet) dependencies.${current}
                );
              in
              follow (lib.head candidates) (path ++ [ current ]);
        in
        follow (lib.head remaining) [ ];

      # Kahn's algorithm builds the result in reverse (tail cons with [ next ] ++ result),
      # then reverses at the end to produce source-first topological order.
      # This is deliberate: appending to the end would be O(N²), while head cons + reverse is O(N).
      go =
        remainingCount: ready: indegree: result:
        if remainingCount == 0 then
          lib.reverseList result
        else if ready == [ ] then
          let
            cycle = findCycle indegree;
          in
          throw ''
            module dependency cycle detected (${side} side)

              ${lib.concatStringsSep " -> " cycle}

            hint: remove one of the ordering constraints, or move shared options into a common module
          ''
        else
          let
            next = lib.head ready;
            deps = dependents.${next} or [ ];
            newVals = map (dep: lib.nameValuePair dep (indegree.${dep} - 1)) deps;
            newIndegree = if newVals == [ ] then indegree else indegree // builtins.listToAttrs newVals;
            newlyReady = lib.filter (nv: nv.value == 0) newVals;
            nextReady = mergeSorted (lib.tail ready) (map (nv: nv.name) newlyReady);
          in
          go (remainingCount - 1) nextReady newIndegree ([ next ] ++ result);
    in
    go (builtins.length enabledNames) initialReady initialIndegree [ ];

  buildGraph =
    {
      grouped,
      side,
      moduleGroups ? { },
    }:
    let
      sideModules = grouped.${side};
      groups =
        if !builtins.isAttrs moduleGroups then
          throw "moduleGroups must be an attrset"
        else
          lib.mapAttrs (
            name: value:
            readGroupMembers {
              inherit name value side;
            }
          ) moduleGroups;
      rawNodes = builtins.deepSeq groups (
        lib.mapAttrs (
          name: paths:
          let
            metadata =
              grouped.meta.${name} or {
                path = "<unknown>";
                value = { };
              };
            raw = metadata.value;
            sideRaw = raw.${side} or { };
            sideConfig =
              if builtins.isAttrs sideRaw then
                sideRaw
              else
                throw ''
                  invalid module dependency metadata

                  '${side}' in ${toString metadata.path} must be an attrset
                '';
            enableValue = sideConfig.enable or true;
            enabled =
              if builtins.isBool enableValue then
                enableValue
              else
                throw ''
                  invalid module dependency metadata

                  '${side}.enable' in ${toString metadata.path} must be a boolean
                '';
            field =
              key:
              lib.unique (
                readStringList {
                  field = key;
                  source = toString metadata.path;
                  value = raw.${key} or [ ];
                }
                ++ readStringList {
                  field = "${side}.${key}";
                  source = toString metadata.path;
                  value = sideConfig.${key} or [ ];
                }
              );
            requiresGroups = field "requiresGroups";
            unknownGroups = lib.filter (group: !builtins.hasAttr group groups) requiresGroups;
            groupRequires = lib.unique (lib.concatMap (group: groups.${group}) requiresGroups);
            directRequires = field "requires";
          in
          if !enabled then
            null
          else if unknownGroups != [ ] then
            throw ''
              module references an unknown module group (${side} side)

                '${name}' references: ${lib.concatStringsSep ", " unknownGroups}
            ''
          else
            {
              inherit
                name
                paths
                directRequires
                groupRequires
                requiresGroups
                ;
              metaPath = metadata.path;
              requires = lib.unique (directRequires ++ groupRequires);
              after = field "after";
              before = field "before";
              wants = field "wants";
              conflicts = field "conflicts";
              provides = field "provides";
              requiresCapabilities = field "requiresCapabilities";
            }
        ) sideModules
      );
      baseNodes = lib.filterAttrs (_: node: node != null) rawNodes;
      names = builtins.attrNames baseNodes;
      references = lib.concatMap (
        name:
        let
          node = baseNodes.${name};
          refsFor = kind: targets: map (target: { inherit name kind target; }) targets;
        in
        refsFor "requires" node.requires
        ++ refsFor "after" node.after
        ++ refsFor "before" node.before
        ++ refsFor "wants" node.wants
        ++ refsFor "conflicts" node.conflicts
      ) names;
      unknown = lib.filter (ref: !builtins.hasAttr ref.target baseNodes) references;
      selfReferences = lib.filter (ref: ref.name == ref.target) references;
      conflictSets = lib.mapAttrs (_: node: lib.genAttrs node.conflicts (_: true)) baseNodes;
      contradictions = lib.concatMap (
        name:
        map (target: { inherit name target; }) (
          lib.filter (
            target: builtins.hasAttr target conflictSets.${name} || builtins.hasAttr name conflictSets.${target}
          ) baseNodes.${name}.requires
        )
      ) names;
      directEdges = lib.concatMap (
        name:
        let
          node = baseNodes.${name};
          makeEdges =
            kind: targets:
            map (target: {
              from = name;
              to = target;
              inherit kind;
            }) targets;
        in
        makeEdges "requires" node.directRequires
        ++ makeEdges "group" node.groupRequires
        ++ makeEdges "after" node.after
        ++ makeEdges "wants" node.wants
        ++ map (target: {
          from = target;
          to = name;
          kind = "before";
        }) node.before
      ) names;
      edgesBySource = lib.groupBy (edge: edge.from) directEdges;
      orderAfterMap = lib.mapAttrs (
        name: _: lib.unique (map (edge: edge.to) (edgesBySource.${name} or [ ]))
      ) baseNodes;
      nodes = lib.mapAttrs (name: node: node // { orderAfter = orderAfterMap.${name}; }) baseNodes;
      edgeKeys = map (edge: "${edge.from}|${edge.to}|${edge.kind}") directEdges;
      edgeIndex = builtins.listToAttrs (
        lib.zipListsWith (key: edge: lib.nameValuePair key edge) edgeKeys directEdges
      );
      edges = builtins.attrValues edgeIndex;
      checkedNodes =
        if unknown != [ ] then
          let
            details = lib.concatMapStringsSep "\n" (
              ref: "  - '${ref.name}' references unknown module '${ref.target}' via ${ref.kind}"
            ) unknown;
          in
          throw ''
            module dependency references an unknown module (${side} side)

            ${details}

            hint: use the module name derived from its directory path, and make sure the target exists on this side
          ''
        else if selfReferences != [ ] then
          let
            details = lib.concatMapStringsSep "\n" (
              ref: "  - '${ref.name}' references itself via '${ref.kind}'"
            ) selfReferences;
          in
          throw ''
            module dependency contains a self reference (${side} side)

            ${details}
          ''
        else if contradictions != [ ] then
          let
            details = lib.concatMapStringsSep "\n" (
              item: "  - '${item.name}' both depends on and conflicts with '${item.target}'"
            ) contradictions;
          in
          throw ''
            module dependency metadata contradicts itself (${side} side)

            ${details}
          ''
        else
          nodes;
      order = topologicalOrder {
        nodes = checkedNodes;
        enabled = names;
        inherit side;
      };
      capabilityPairs = lib.concatMap (
        name: map (capability: { inherit name capability; }) checkedNodes.${name}.provides
      ) (builtins.attrNames checkedNodes);
      capabilities = lib.mapAttrs (_: pairs: sortNames (lib.unique (map (pair: pair.name) pairs))) (
        lib.groupBy (pair: pair.capability) capabilityPairs
      );
    in
    {
      inherit
        side
        edges
        order
        groups
        capabilities
        ;
      nodes = checkedNodes;
    };

  resolve =
    {
      graph,
      enabled,
      target,
      disabledReasons ? { },
    }:
    let
      enabledNames = sortNames (lib.unique enabled);
      enabledSet = lib.genAttrs enabledNames (_: true);
      missing = lib.concatMap (
        name:
        map (dependency: { inherit name dependency; }) (
          lib.filter (dependency: !builtins.hasAttr dependency enabledSet) graph.nodes.${name}.requires
        )
      ) enabledNames;
      capabilityRequirements = lib.concatMap (
        name:
        map (
          capability:
          let
            providers = lib.filter (provider: builtins.hasAttr provider enabledSet) (
              graph.capabilities.${capability} or [ ]
            );
          in
          {
            inherit name capability providers;
          }
        ) graph.nodes.${name}.requiresCapabilities
      ) enabledNames;
      missingCapabilities = lib.filter (item: item.providers == [ ]) capabilityRequirements;
      capabilityEdges = lib.concatMap (
        item:
        map (provider: {
          from = item.name;
          to = provider;
          kind = "capability";
          inherit (item) capability;
        }) item.providers
      ) capabilityRequirements;
      capabilityEdgesBySource = lib.groupBy (edge: edge.from) capabilityEdges;
      effectiveNodes = lib.genAttrs enabledNames (
        name:
        let
          node = graph.nodes.${name};
        in
        {
          orderAfter = lib.unique (
            node.orderAfter ++ map (edge: edge.to) (capabilityEdgesBySource.${name} or [ ])
          );
        }
      );
      rawPairs = lib.concatMap (
        name:
        map (conflict: if name < conflict then "${name}|${conflict}" else "${conflict}|${name}") (
          lib.filter (conflict: builtins.hasAttr conflict enabledSet) graph.nodes.${name}.conflicts
        )
      ) enabledNames;
      uniqueConflictStrings = lib.unique rawPairs;
      conflicts = map (
        pairStr:
        let
          parts = lib.splitString "|" pairStr;
        in
        {
          first = lib.head parts;
          second = lib.last parts;
        }
      ) uniqueConflictStrings;
      order =
        if capabilityEdges == [ ] then
          lib.filter (name: builtins.hasAttr name enabledSet) graph.order
        else
          topologicalOrder {
            nodes = effectiveNodes;
            enabled = enabledNames;
            inherit (graph) side;
          };
    in
    if missing != [ ] then
      let
        details = lib.concatMapStringsSep "\n" (
          item:
          let
            reason = disabledReasons.${item.dependency} or "not selected by role filter";
          in
          "  - '${item.name}' depends on '${item.dependency}', which is not enabled (${reason})"
        ) missing;
      in
      throw ''
        incomplete module dependencies for ${target} (${graph.side} side)

        ${details}

        hint: enable the required modules, or remove the dependency declaration
      ''
    else if missingCapabilities != [ ] then
      let
        details = lib.concatMapStringsSep "\n" (
          item:
          "  - '${item.name}' requires capability '${item.capability}', but no enabled provider offers it"
        ) missingCapabilities;
      in
      throw ''
        incomplete capability dependencies for ${target} (${graph.side} side)

        ${details}
      ''
    else if conflicts != [ ] then
      let
        details = lib.concatMapStringsSep "\n" (
          item: "  - '${item.first}' conflicts with '${item.second}'"
        ) conflicts;
      in
      throw ''
        ${target} enables mutually conflicting modules (${graph.side} side)

        ${details}

        hint: disable one of the conflicting modules
      ''
    else
      {
        inherit order capabilityEdges capabilityRequirements;
      };
in
{
  inherit buildGraph resolve topologicalOrder;
}

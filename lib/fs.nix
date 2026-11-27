{ lib }:

let
  errors = import ./internal/errors.nix { inherit lib; };

  listDir =
    dir:
    let
      entries = builtins.readDir dir;
    in
    map (name: {
      inherit name;
      type = entries.${name};
    }) (builtins.attrNames entries);

  # keep 为精确文件名集合；当 keep 为 null 时收集所有 .nix 文件（供 stray 检测等场景）
  walk =
    dir: keep:
    let
      go =
        prefix: current:
        lib.concatMap (
          entry:
          let
            path = current + "/${entry.name}";
            relative = if prefix == "" then entry.name else prefix + "/${entry.name}";
            base = entry.name;
          in
          if entry.type == "directory" then
            if lib.hasPrefix "." base || base == "result" then [ ] else go relative path
          else if lib.hasSuffix ".nix" base && (keep == null || builtins.hasAttr base keep) then
            [
              {
                inherit
                  base
                  path
                  ;
                rel = relative;
              }
            ]
          else
            [ ]
        ) (listDir current);
    in
    lib.sort (a: b: a.rel < b.rel) (go "" dir);

  flattenTree =
    tree:
    let
      go =
        prefix: value:
        lib.concatMap (
          name:
          let
            item = value.${name};
            key = if prefix == "" then name else "${prefix}.${name}";
          in
          if builtins.isAttrs item then go key item else [ (lib.nameValuePair key item) ]
        ) (builtins.attrNames value);
    in
    builtins.listToAttrs (go "" tree);

  readMetadata =
    path:
    if !builtins.pathExists path then
      { }
    else
      let
        value = import path;
      in
      if builtins.isAttrs value && !builtins.isFunction value then
        value
      else
        errors.metadataFileMustReturnAttrSet {
          inherit path;
          type = builtins.typeOf value;
        };

  groupModules =
    dir:
    if !builtins.pathExists dir then
      {
        nixos = { };
        home = { };
        meta = { };
        index = { };
      }
    else
      let
        magic = [
          "options.nix"
          "default.nix"
          "nixos.nix"
          "home.nix"
          "meta.nix"
        ];
        sharedMagic = [
          "options.nix"
          "default.nix"
        ];
        magicSet = lib.genAttrs magic (_: true);
        # 单次遍历收集全部 .nix 文件，再按 magic / stray 拆分，避免重复扫描目录树
        allNixFiles = walk dir null;
        relevantAll = lib.filter (file: builtins.hasAttr file.base magicSet) allNixFiles;
        strayFiles = lib.filter (file: !builtins.hasAttr file.base magicSet) allNixFiles;
        strayWarned = lib.forEach strayFiles (
          file:
          builtins.trace "warning: file '${file.rel}' under modules/ is not a magic file and will not be auto-imported; import it explicitly from a module if needed" file
        );
        # deepSeq 强制遍历 strayWarned 以输出 trace 告警（副作用式警告，否则惰性永不求值）
        relevant = builtins.deepSeq strayWarned (lib.filter (file: file.base != "meta.nix") relevantAll);
        folderOf = file: lib.removeSuffix ("/" + file.base) file.rel;
        nameOf = folder: lib.replaceStrings [ "/" ] [ "." ] folder;
        folderRecords =
          map
            (folder: {
              inherit folder;
              name = nameOf folder;
            })
            (
              builtins.attrNames (
                builtins.listToAttrs (map (file: lib.nameValuePair (folderOf file) true) relevant)
              )
            );
        # 按模块名分组检测冲突：同一名字的所有目录一次性完整列出，
        # 保证三方及以上冲突也能报告全部路径。
        collisionGroups = lib.filterAttrs (_: group: builtins.length group > 1) (
          lib.groupBy (record: record.name) folderRecords
        );
        collisionDetails = lib.concatMapStringsSep "\n" (
          name:
          let
            paths = map (record: toString (dir + "/${record.folder}")) collisionGroups.${name};
          in
          "  - '${name}': ${lib.concatStringsSep ", " paths}"
        ) (builtins.attrNames collisionGroups);
        checkedFolders =
          if collisionGroups != { } then
            throw ''
              module discovery detected name collisions

              the following module names are defined in multiple directories:
              ${collisionDetails}

              hint: rename directories to ensure each module has a unique name
            ''
          else
            folderRecords;
        fileIndex = builtins.listToAttrs (map (file: lib.nameValuePair file.rel file.path) relevantAll);
        pathFor =
          folder: base:
          let
            relative = if folder == "" then base else "${folder}/${base}";
          in
          fileIndex.${relative} or null;
        # 每个目录只解析一次 shared / 分侧文件与 meta，供 nixos/home/index 复用。
        recordFor =
          record:
          let
            shared = lib.filter (path: path != null) (map (base: pathFor record.folder base) sharedMagic);
            nixosOnly =
              let
                p = pathFor record.folder "nixos.nix";
              in
              lib.optional (p != null) p;
            homeOnly =
              let
                p = pathFor record.folder "home.nix";
              in
              lib.optional (p != null) p;
            metaFilePath = pathFor record.folder "meta.nix";
            metaPath = if metaFilePath != null then metaFilePath else dir + "/${record.folder}/meta.nix";
          in
          record
          // {
            inherit
              shared
              nixosOnly
              homeOnly
              metaPath
              ;
            nixos = shared ++ nixosOnly;
            home = shared ++ homeOnly;
            meta = {
              path = metaPath;
              value = if metaFilePath != null then readMetadata metaFilePath else { };
            };
          };
        records = map recordFor checkedFolders;
        groupOf =
          key:
          builtins.listToAttrs (
            lib.concatMap (
              record: lib.optional (record.${key} != [ ]) (lib.nameValuePair record.name record.${key})
            ) records
          );
        nixos = groupOf "nixos";
        home = groupOf "home";
        meta = builtins.listToAttrs (map (record: lib.nameValuePair record.name record.meta) records);
        index = builtins.listToAttrs (
          map (
            record:
            lib.nameValuePair record.name {
              inherit (record)
                folder
                name
                shared
                nixosOnly
                homeOnly
                nixos
                home
                meta
                ;
              role = lib.head (lib.splitString "/" record.folder);
              common = lib.hasPrefix "_" record.folder;
            }
          ) records
        );
      in
      {
        inherit
          nixos
          home
          meta
          index
          ;
      };

  importModules =
    dir:
    let
      grouped = groupModules dir;
    in
    {
      nixos = lib.concatLists (lib.attrValues grouped.nixos);
      home = lib.concatLists (lib.attrValues grouped.home);
    };
in
{
  inherit
    listDir
    walk
    flattenTree
    readMetadata
    importModules
    groupModules
    ;
}

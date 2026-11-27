# discover.nix — 目录递归扫描和约定发现
#
# 此模块是 Snowveil 的核心发现引擎。它根据目录约定自动扫描项目，发现并
# 加载所有主机、模块、Home Manager 配置、packages、overlays 等。
#
# 主机目录约定 (hosts/):
#   hosts/<name>/
#     ├── default.nix       (必需) 主机配置模块
#     ├── meta.nix          (必需) system、roles、profiles 等元数据
#     ├── hardware.nix      (可选) 硬件配置
#     ├── disk.nix          (可选) 分区配置
#     └── network.nix       (可选) 网络配置
#
# 模块目录约定 (modules/):
#   modules/
#     └── <role>/
#         └── <module>/
#             ├── default.nix      (可选) 共享配置
#             ├── nixos.nix        (可选) NixOS 特定配置
#             └── home.nix         (可选) Home Manager 特定配置
#
# 注意：meta.nix 仅作为元数据读取；其余 .nix 文件不会自动导入（仅输出 trace 警告）。
{
  lib,
  fs,
  projectRoot,
  moduleRegistries,
  moduleGroups ? { },
  profiles ? { },
}:

let
  depGraph = import ./internal/depgraph.nix { inherit lib; };
  profileTools = import ./internal/profiles.nix { inherit lib; };
  errors = import ./internal/errors.nix { inherit lib; };

  readDirAt =
    rel:
    let
      target = projectRoot + "/" + rel;
    in
    if builtins.pathExists target then builtins.readDir target else { };

  listDirAt =
    rel:
    let
      entries = readDirAt rel;
    in
    map (name: {
      inherit name;
      type = entries.${name};
    }) (builtins.attrNames entries);

  onlyDirs = es: lib.filter (e: e.type == "directory") es;
  onlyFiles = es: lib.filter (e: e.type == "regular") es;
  nixFiles = es: lib.filter (e: lib.hasSuffix ".nix" e.name) (onlyFiles es);
  # 约定目录只有少量条目，对已读取的条目列表做线性扫描，
  # 避免每次存在性探测都重建一份条目名索引。
  hasEntry = entries: name: lib.any (e: e.name == name) entries;

  readMetadata = fs.readMetadata;

  namedOutputsAt =
    dir:
    let
      entries = readDirAt dir;
      subdirs = lib.filter (name: entries.${name} == "directory") (builtins.attrNames entries);
    in
    map (name: {
      inherit name;
      path = projectRoot + "/${dir}/" + name + "/default.nix";
      meta = readMetadata (projectRoot + "/${dir}/" + name + "/meta.nix");
    }) (lib.filter (name: (readDirAt "${dir}/${name}") ? "default.nix") subdirs);

  hostFragmentFiles = [
    "hardware.nix"
    "disk.nix"
    "network.nix"
  ];

  parseHostDir =
    e:
    let
      rawName = e.name;
      relDir = "hosts/" + rawName;
      entries = listDirAt relDir;
      metaPath = projectRoot + "/${relDir}/meta.nix";
      defPath = projectRoot + "/${relDir}/default.nix";
      knownFiles = lib.genAttrs (
        [
          "meta.nix"
          "default.nix"
        ]
        ++ hostFragmentFiles
      ) (_: true);
      strayFiles = map (f: f.name) (
        lib.filter (f: !builtins.hasAttr f.name knownFiles) (nixFiles entries)
      );
      withStrayWarning =
        if strayFiles == [ ] then
          lib.id
        else
          builtins.trace "warning: files ${lib.concatStringsSep ", " strayFiles} under hosts/${rawName}/ are not host magic files and will not be auto-imported; import them explicitly from the host module if needed";
    in
    if !hasEntry entries "meta.nix" then
      throw "hosts/${rawName}/meta.nix is required"
    else if !hasEntry entries "default.nix" then
      throw "hosts/${rawName}/default.nix is required"
    else
      let
        meta = readMetadata metaPath;
        fragmentPaths = map (name: projectRoot + "/${relDir}/${name}") (
          lib.filter (hasEntry entries) hostFragmentFiles
        );
      in
      withStrayWarning {
        dir = rawName;
        name = rawName;
        path = defPath;
        modulePaths = [ defPath ] ++ fragmentPaths;
        inherit metaPath;
        inherit meta;
        system =
          let
            sys = meta.system or null;
          in
          if sys == null then errors.missingHostSystem rawName else sys;
      };

  localGroupedModules =
    if builtins.pathExists (projectRoot + "/modules") then
      fs.groupModules (projectRoot + "/modules")
    else
      {
        nixos = { };
        home = { };
        meta = { };
        index = { };
      };

  moduleGraph = {
    nixos = depGraph.buildGraph {
      grouped = localGroupedModules;
      side = "nixos";
      inherit moduleGroups;
    };
    home = depGraph.buildGraph {
      grouped = localGroupedModules;
      side = "home";
      inherit moduleGroups;
    };
  };

  knownModuleSets = lib.mapAttrs (
    _: graph: lib.genAttrs (builtins.attrNames graph.nodes) (_: true)
  ) moduleGraph;

  localAutoModules = {
    nixos = lib.concatMap (name: localGroupedModules.nixos.${name}) moduleGraph.nixos.order;
    home = lib.concatMap (name: localGroupedModules.home.${name}) moduleGraph.home.order;
  };

  fileProfiles = builtins.listToAttrs (
    map (
      file:
      lib.nameValuePair (lib.removeSuffix ".nix" file.name) {
        source = "profiles/${file.name}";
        value = import (projectRoot + "/profiles/" + file.name);
      }
    ) (nixFiles (listDirAt "profiles"))
  );

  duplicateProfiles = lib.filter (name: builtins.hasAttr name profiles) (
    builtins.attrNames fileProfiles
  );

  allProfileDefs =
    if duplicateProfiles != [ ] then
      errors.duplicateProfiles duplicateProfiles
    else
      fileProfiles
      // lib.mapAttrs (name: value: {
        source = "mkFlake.profiles.${name}";
        inherit value;
      }) profiles;

  normalizedProfiles = lib.mapAttrs (
    name: def:
    profileTools.readProfile {
      inherit name;
      inherit (def) source value;
    }
    // {
      inherit (def) source;
    }
  ) allProfileDefs;

  resolvedProfiles = profileTools.resolveProfiles normalizedProfiles;

  profiles' = lib.mapAttrs (name: profile: {
    inherit (profile) source extends;
    nixos = profileTools.checkMembers {
      profile = name;
      inherit (profile) source;
      side = "nixos";
      members = profile.nixos;
      knownSet = knownModuleSets.nixos;
    };
    home = profileTools.checkMembers {
      profile = name;
      inherit (profile) source;
      side = "home";
      members = profile.home;
      knownSet = knownModuleSets.home;
    };
  }) resolvedProfiles;

  registryModules =
    lib.foldl'
      (acc: registry: {
        nixos = acc.nixos ++ registry.modules.nixos or [ ];
        home = acc.home ++ registry.modules.home or [ ];
      })
      {
        nixos = [ ];
        home = [ ];
      }
      moduleRegistries;

  rawPackageDirs = onlyDirs (listDirAt "packages");

  directPackages = map (d: {
    inherit (d) name;
    path = projectRoot + "/packages/" + d.name + "/default.nix";
    meta = readMetadata (projectRoot + "/packages/" + d.name + "/meta.nix");
    explicitSystem = null;
  }) (lib.filter (d: (readDirAt ("packages/" + d.name)) ? "default.nix") rawPackageDirs);

  systemFirstPackages = lib.concatMap (
    systemDir:
    let
      subEntries = readDirAt ("packages/" + systemDir.name);
    in
    if subEntries ? "default.nix" then
      [ ]
    else
      let
        subDirs = lib.filter (name: subEntries.${name} == "directory") (builtins.attrNames subEntries);
      in
      map
        (name: {
          inherit name;
          path = projectRoot + "/packages/" + systemDir.name + "/" + name + "/default.nix";
          meta = readMetadata (projectRoot + "/packages/" + systemDir.name + "/" + name + "/meta.nix");
          explicitSystem = systemDir.name;
        })
        (lib.filter (name: (readDirAt ("packages/" + systemDir.name + "/" + name)) ? "default.nix") subDirs)
  ) rawPackageDirs;

  hosts = lib.filter (host: host != null) (map parseHostDir (onlyDirs (listDirAt "hosts")));
  hostsByName = builtins.listToAttrs (map (host: lib.nameValuePair host.name host) hosts);

  homes = map (
    directory:
    let
      entries = listDirAt ("homes/" + directory.name);
      files = nixFiles entries;
      defaultPath =
        let
          path = projectRoot + "/homes/" + directory.name + "/default.nix";
        in
        if hasEntry files "default.nix" then path else null;
      # meta.nix 仅作元数据，不视为 host 关联 home
      hostFiles = lib.filter (file: file.name != "default.nix" && file.name != "meta.nix") files;
      hostModules = builtins.listToAttrs (
        map (
          file:
          lib.nameValuePair (lib.removeSuffix ".nix" file.name) (
            projectRoot + "/homes/" + directory.name + "/" + file.name
          )
        ) hostFiles
      );
      meta =
        if hasEntry entries "meta.nix" then
          readMetadata (projectRoot + "/homes/" + directory.name + "/meta.nix")
        else
          { };
    in
    {
      user = directory.name;
      inherit defaultPath hostModules meta;
      hosts = builtins.attrNames hostModules;
    }
  ) (onlyDirs (listDirAt "homes"));
  homesByUser = builtins.listToAttrs (map (home: lib.nameValuePair home.user home) homes);

  normalizeHosts =
    user: declaredHosts: homeHosts:
    let
      hosts = if declaredHosts == null then homeHosts else lib.unique (declaredHosts ++ homeHosts);
    in
    if hosts == [ ] then
      errors.missingUserHosts user
    else if !builtins.isList hosts then
      errors.invalidUserHosts user
    else if !lib.all (host: builtins.isString host) hosts then
      errors.invalidUserHosts user
    else
      hosts;

  parseUserDir =
    e:
    let
      rawName = e.name;
      entries = listDirAt ("users/" + rawName);
      metaPath = projectRoot + "/users/" + rawName + "/meta.nix";
      defPath = projectRoot + "/users/" + rawName + "/default.nix";
    in
    if !hasEntry entries "meta.nix" then
      null
    else
      let
        meta = readMetadata metaPath;
      in
      {
        name = rawName;
        inherit metaPath meta;
        defaultPath = if hasEntry entries "default.nix" then defPath else null;
        hosts = normalizeHosts rawName (meta.hosts or null) (homesByUser.${rawName}.hosts or [ ]);
      };

  users = lib.filter (user: user != null) (map parseUserDir (onlyDirs (listDirAt "users")));
  usersByName = builtins.listToAttrs (map (user: lib.nameValuePair user.name user) users);
  homeHostEntries = lib.concatMap (
    home:
    map (host: {
      inherit host;
      user = home.user;
    }) home.hosts
  ) homes;
  validateHomeHosts = lib.forEach homeHostEntries (
    entry:
    if !builtins.hasAttr entry.host hostsByName then
      throw "homes/${entry.user}/${entry.host}.nix references an undiscovered host"
    else if !builtins.hasAttr entry.user usersByName then
      throw "homes/${entry.user}/${entry.host}.nix requires users/${entry.user}/meta.nix"
    else
      true
  );
  validateUserHosts = lib.forEach users (
    user:
    lib.forEach user.hosts (
      host:
      if builtins.hasAttr host hostsByName then
        true
      else
        throw "users/${user.name}/meta.nix references an undiscovered host '${host}'"
    )
  );
  usersByHost = lib.mapAttrs (_: us: map (user: user.name) us) (
    lib.groupBy (entry: entry.host) (
      lib.concatMap (
        user:
        map (host: {
          inherit host;
          inherit (user) name;
        }) user.hosts
      ) (builtins.deepSeq [ validateHomeHosts validateUserHosts ] users)
    )
  );

in
{
  inherit
    localGroupedModules
    localAutoModules
    moduleGraph
    registryModules
    readMetadata
    nixFiles
    listDirAt
    onlyDirs
    hosts
    hostsByName
    homes
    homesByUser
    users
    usersByName
    usersByHost
    ;

  profiles = profiles';

  packages = directPackages ++ systemFirstPackages;

  overlays =
    let
      entries = readDirAt "overlays";
      subdirs = lib.filter (name: entries.${name} == "directory") (builtins.attrNames entries);
    in
    map (name: {
      inherit name;
      path = projectRoot + "/overlays/" + name + "/default.nix";
      meta = readMetadata (projectRoot + "/overlays/" + name + "/meta.nix");
    }) (lib.filter (name: (readDirAt ("overlays/" + name)) ? "default.nix") subdirs);

  apps = namedOutputsAt "apps";
  shells = namedOutputsAt "shells";
  checks = namedOutputsAt "checks";

  formatter =
    let
      path = projectRoot + "/formatter/default.nix";
    in
    if (readDirAt "formatter") ? "default.nix" then
      {
        inherit path;
        meta = readMetadata (projectRoot + "/formatter/meta.nix");
      }
    else
      null;

  deploy =
    let
      path = projectRoot + "/deploy/default.nix";
    in
    if (readDirAt "deploy") ? "default.nix" then
      {
        inherit path;
        meta = readMetadata (projectRoot + "/deploy/meta.nix");
      }
    else
      null;

  libFiles = nixFiles (listDirAt "lib");
}

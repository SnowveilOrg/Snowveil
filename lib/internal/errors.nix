# 统一的错误消息定义
# 避免整个代码库中错误消息格式不一致
# 注意：仅保留实际被引用的构造函数；outputs.* 的校验错误消息
# 目前内联在 lib/internal/validation.nix 中（措辞略有差异），统一收敛
# 到本文件是后续工作，新增错误时应优先在此定义并集中调用。
{ lib }:

{
  missingHostSystem =
    host:
    throw ''
      error: host system not declared

      hosts/${host}/meta.nix must declare system (e.g. system = "x86_64-linux")
      see documentation: https://github.com/SnowveilOrg/Snowveil/docs/guide'';

  unknownHost =
    host:
    throw ''
      error: host not discovered

      host '${host}' was not discovered
      create hosts/${host}/ with the following structure:
        hosts/${host}/
          ├── default.nix     (required)
          ├── meta.nix        (required, must declare system)
          ├── hardware.nix    (optional)
          ├── disk.nix        (optional)
          └── network.nix     (optional)'';

  invalidRoleType =
    type:
    throw ''
      error: invalid role type

      host role/roles must be a string or list of strings
      got: ${type}'';

  invalidProfileType =
    type:
    throw ''
      error: invalid profile type

      host profiles must be a string or list of strings
      got: ${type}'';

  invalidMetadataType =
    {
      file,
      expected,
      got,
    }:
    throw ''
      error: invalid metadata in ${file}

      expected: ${expected}
      got: ${got}'';

  duplicateProfiles =
    duplicates:
    throw ''
      error: profile name conflict

      the following profiles are defined in both profiles/ and mkFlake.profiles:
      ${lib.concatStringsSep "\n" (map (p: "  - ${p}") duplicates)}
      keep only one definition per profile'';

  metadataFileMustReturnAttrSet =
    {
      path,
      type,
    }:
    throw ''
      error: metadata file must return an attribute set

      file: ${toString path}
      got: ${type}
      remove function wrappers or null returns'';

  missingUserHosts =
    user:
    throw ''
      error: user hosts not declared

      users/${user}/meta.nix must declare hosts
      example:
        hosts = [ "nixos-desktop" "nixos-laptop" ]'';

  invalidUserHosts =
    user:
    throw ''
      error: invalid user hosts

      users/${user}/meta.nix hosts must be a list of strings
      example:
        hosts = [ "nixos-desktop" "nixos-laptop" ]'';

}

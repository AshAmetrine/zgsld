{
  config,
  lib,
  pkgs,
  utils,
  ...
}:
let
  cfg = config.services.zgsld;
  x11Support = cfg.package.x11Support;
  xserverBin = config.services.xserver.displayManager.xserverBin;
  xserverArgs = config.services.xserver.displayManager.xserverArgs;

  # xserverArgs contains shell fragments such as "-nolisten tcp".
  xserverWrapper = pkgs.writeShellScript "zgsld-xserver" ''
    exec ${lib.escapeShellArg (toString xserverBin)} ${toString xserverArgs} "$@"
  '';

  tomlFmt = pkgs.formats.toml { };

  defaultConfig = {
    vt.number = cfg.vt;
    session = {
      service_name = "zgsld";
    };
    greeter = {
      user = "greeter";
      service_name = "zgsld-greeter";
      session_type = cfg.greeter.sessionType;
      command = cfg.greeter.command;
    };
  }
  // lib.optionalAttrs x11Support {
    x11.command = [ "${xserverWrapper}" ];
  };

  finalConfig = lib.recursiveUpdate defaultConfig cfg.settings;

  greeterUser = finalConfig.greeter.user;
  pamModules = "${config.security.pam.package}/lib/security";
in
{
  options.services.zgsld = {
    enable = lib.mkEnableOption "zgsld daemon";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.zgsld;
      description = ''
        The `zgsld` package to run.
      '';
    };

    settings = lib.mkOption {
      type = tomlFmt.type;
      default = { };
      description = ''
        Additional TOML settings merged into the generated `zgsld.toml`.
      '';
    };

    vt = lib.mkOption {
      type = lib.types.ints.between 1 63;
      default = 1;
      description = ''
        VT to switch to before launching the greeter.
      '';
    };

    waitForPlymouth = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Whether to wait for Plymouth to exit before starting zgsld.
        Disable this when the greeter handles Plymouth shutdown itself.
      '';
    };

    greeter = {
      command = lib.mkOption {
        type = lib.types.nonEmptyListOf lib.types.str;
        example = [ "/run/current-system/sw/bin/zgsld-agetty-greeter" ];
        description = ''
          Greeter executable and arguments.
        '';
      };

      sessionType = lib.mkOption {
        type = lib.types.enum [
          "command"
          "x11"
        ];
        default = "command";
        description = ''
          Session backend used for the greeter.
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.greeter.sessionType != "x11" || x11Support != false;
        message = ''
          services.zgsld.greeter.sessionType = "x11" requires an x11-enabled package.
          Set services.zgsld.package = pkgs.zgsld.override { x11Support = true; }.
        '';
      }
    ];

    services.displayManager.enable = lib.mkDefault true;
    services.xserver.display = lib.mkIf x11Support null;
    services.xserver.displayManager.lightdm.enable = false;
    systemd.defaultUnit = "graphical.target";
    systemd.services."autovt@tty${toString cfg.vt}".enable = false;

    users.users.${greeterUser} = {
      isSystemUser = true;
      group = greeterUser;
    };

    users.groups.${greeterUser} = { };

    security.pam.services = {
      zgsld = {
        startSession = true;
        enableGnomeKeyring = lib.mkDefault config.services.gnome.gnome-keyring.enable;
      };
      zgsld-greeter = {
        startSession = true;
        setLoginUid = false;
        unixAuth = false;
      };
      zgsld-autologin = {
        useDefaultRules = false;
        rules = {
          auth = utils.pam.autoOrderRules [
            {
              name = "nologin";
              control = "requisite";
              modulePath = "${pamModules}/pam_nologin.so";
            }
            {
              name = "normal-user";
              control = "required";
              modulePath = "${pamModules}/pam_succeed_if.so";
              settings.quiet = true;
              args = lib.mkBefore [
                "uid"
                ">="
                "1000"
              ];
            }
            {
              name = "permit";
              control = "required";
              modulePath = "${pamModules}/pam_permit.so";
            }
          ];
        }
        // lib.genAttrs [ "account" "password" "session" ] (
          _:
          utils.pam.autoOrderRules [
            {
              name = "zgsld";
              control = "include";
              modulePath = "zgsld";
            }
          ]
        );
      };
    };

    systemd.services.zgsld = {
      description = "Zig Greeter and Session Launcher Daemon";
      aliases = [ "display-manager.service" ];
      wantedBy = [ "graphical.target" ];
      wants = [ "systemd-user-sessions.service" ];
      after = [
        "systemd-user-sessions.service"
        "getty@tty${toString cfg.vt}.service"
      ]
      ++ lib.optional cfg.waitForPlymouth "plymouth-quit-wait.service";
      restartIfChanged = false;
      conflicts = [ "getty@tty${toString cfg.vt}.service" ];
      serviceConfig = {
        Type = "idle";
        ExecStart = "${lib.getExe cfg.package} --config ${tomlFmt.generate "zgsld.toml" finalConfig}";
        Restart = "on-failure";
        RestartSec = "1s";
      };
    };
  };
}

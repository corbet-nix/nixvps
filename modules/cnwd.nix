# SPDX-License-Identifier: MIT OR Apache-2.0
# cnwd.nix -- parameterized NixOS module for the cnwd node self-recovery
# watchdog.
#
# This module lives in a public repository and carries no deployment facts,
# private hostnames, IP addresses, VM identifiers, or secret paths. The
# caller supplies the cnwd binary package, optional cbrm CLI package, node
# table, API server endpoints, and credentials wiring.
#
# Enable via `nixvps.cnwd.enable = true;`.

{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.nixvps.cnwd;

  validThresholdKeys = [
    "not_ready_min"
    "cooldown"
    "max_failed_attempts"
    "attempt_timeout"
    "stop_timeout"
    "start_timeout"
    "ready_timeout"
    "poll"
    "reset_timeout"
  ];

  invalidThresholdKeys = lib.filter (k: !(builtins.elem k validThresholdKeys)) (
    builtins.attrNames cfg.thresholds
  );

  vmIds = map (n: n.vm) cfg.nodes;

  renderNode =
    node:
    {
      inherit (node)
        name
        vm
        public
        backbone
        ;
    }
    // lib.optionalAttrs (node.netbird != null) {
      inherit (node) netbird;
    };

  configData = {
    nodes = map renderNode cfg.nodes;
    kube_servers = cfg.kubeServers;
    kubeconfig_extract = cfg.kubeconfigExtract;
    log_prefix = cfg.logPrefix;
    cluster_name = cfg.clusterName;
    cfg = cfg.thresholds;
  }
  // lib.optionalAttrs (cfg.kubeconfigSecret != null) {
    kubeconfig_secret = cfg.kubeconfigSecret;
  }
  // lib.optionalAttrs (cfg.heartbeatUrl != null) {
    heartbeat_url = cfg.heartbeatUrl;
  }
  // lib.optionalAttrs (cfg.heartbeatToken != null) {
    heartbeat_token = cfg.heartbeatToken;
  }
  // lib.optionalAttrs (cfg.statusStripPrefix != null) {
    status_strip_prefix = cfg.statusStripPrefix;
  };

  configFile = (pkgs.formats.json { }).generate "${cfg.serviceName}-config.json" configData;

  # An instance that watches single machines outside any cluster: no kubeconfig,
  # kubectl, sops or panel CLI of its own, its state and events in its own
  # StateDirectory.
  watchers = lib.filterAttrs (_: w: w.enable) cfg.machineWatchers;

  watcherConfig =
    name: w:
    (pkgs.formats.json { }).generate "${name}-config.json" (
      {
        inherit (w) machines witnesses;
        log_prefix = name;
        events_file = "/var/lib/${name}/events.jsonl";
        cfg = w.thresholds;
      }
      // lib.optionalAttrs (w.heartbeatUrl != null) {
        heartbeat_url = w.heartbeatUrl;
      }
      // lib.optionalAttrs (w.heartbeatToken != null) {
        heartbeat_token = w.heartbeatToken;
      }
    );

  watcherService = name: w: {
    description = "cnwd machine watchdog (${name})";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];

    # Never interrupt a reset command during nixos-rebuild switch.
    restartIfChanged = false;
    stopIfChanged = false;

    path = [ w.package ] ++ w.extraPath;
    environment = {
      HOME = w.home;
    }
    // w.extraEnvironment;

    serviceConfig = {
      Type = "oneshot";
      User = w.user;
      StateDirectory = name;
      StateDirectoryMode = "0700";
      ExecStart = "${lib.getExe w.package} --state-dir %S/${name} --config ${watcherConfig name w}";
      TimeoutStartSec = w.timeoutStartSec;
      CapabilityBoundingSet = [ "" ];
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = "read-only";
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_UNIX"
        "AF_NETLINK"
      ];
      Nice = 10;
    };
  };

  watcherTimer = name: w: {
    description = "Timer for ${name}";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = w.onCalendar;
      RandomizedDelaySec = w.randomizedDelaySec;
      Persistent = false;
    };
  };

  watcherAssertions = lib.concatLists (
    lib.mapAttrsToList (name: w: [
      {
        assertion = w.machines != [ ] && w.witnesses != [ ];
        message = "nixvps.cnwd.machineWatchers.${name} needs machines and witnesses";
      }
      {
        assertion = !(cfg.enable && name == cfg.serviceName);
        message = "nixvps.cnwd.machineWatchers.${name} has the name of the cluster watchdog";
      }
      {
        assertion = lib.all (k: builtins.elem k validThresholdKeys) (builtins.attrNames w.thresholds);
        message = "nixvps.cnwd.machineWatchers.${name}.thresholds contains unknown key(s) (valid: ${lib.concatStringsSep ", " validThresholdKeys})";
      }
    ]) watchers
  );

  machineSubmodule = lib.types.submodule {
    options = {
      name = lib.mkOption {
        type = lib.types.str;
        description = "Name of the machine in status lines and events.";
      };

      probes = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        description = "`IP:port` addresses; the machine is silent when none accepts a TCP connection.";
      };

      reset = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        description = "The reset command: program and arguments, run without a shell.";
      };
    };
  };

  watcherSubmodule = lib.types.submodule {
    options = {
      enable = lib.mkEnableOption "this machine watchdog";

      package = lib.mkOption {
        type = lib.types.package;
        description = "Package providing a `cnwd` that knows machines (0.2.0 or later).";
      };

      user = lib.mkOption {
        type = lib.types.str;
        description = "System user account under which the service runs.";
      };

      home = lib.mkOption {
        type = lib.types.str;
        description = "Value of `HOME` for the service environment.";
      };

      machines = lib.mkOption {
        type = lib.types.listOf machineSubmodule;
        default = [ ];
        description = "Machines watched. Must be non-empty when enabled.";
      };

      witnesses = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "`IP:port` addresses elsewhere, of every address family probed. Must be non-empty when enabled.";
      };

      thresholds = lib.mkOption {
        type = lib.types.attrsOf lib.types.int;
        default = { };
        description = "Optional threshold overrides written to the JSON `cfg` object.";
      };

      heartbeatUrl = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Optional external heartbeat endpoint URL.";
      };

      heartbeatToken = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Optional bearer token sent with heartbeat POST requests.";
      };

      extraEnvironment = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        description = "Environment of the service, for what the reset command reads.";
      };

      extraPath = lib.mkOption {
        type = lib.types.listOf lib.types.package;
        default = [ ];
        description = "Packages on the service `PATH`, the reset command's among them.";
      };

      onCalendar = lib.mkOption {
        type = lib.types.str;
        default = "*:0/5";
        description = "systemd `OnCalendar=` schedule. cnwd restarts its silence clock after a gap of twice the threshold.";
      };

      randomizedDelaySec = lib.mkOption {
        type = lib.types.str;
        default = "30s";
        description = "systemd `RandomizedDelaySec=` jitter.";
      };

      timeoutStartSec = lib.mkOption {
        type = lib.types.str;
        default = "600";
        description = "systemd `TimeoutStartSec=` bound on a single run.";
      };
    };
  };

  nodeSubmodule = lib.types.submodule {
    options = {
      name = lib.mkOption {
        type = lib.types.str;
        description = "Cluster node name as reported by the Kubernetes API.";
      };

      vm = lib.mkOption {
        type = lib.types.str;
        description = "Provider VM identifier passed to the panel CLI.";
      };

      public = lib.mkOption {
        type = lib.types.str;
        description = "Public IP address or hostname probed for reachability.";
      };

      backbone = lib.mkOption {
        type = lib.types.str;
        description = "Backbone IP address or hostname probed for reachability.";
      };

      netbird = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Optional overlay address carried for deployment-table parity.";
      };
    };
  };
in
{
  options.nixvps.cnwd = {
    enable = lib.mkEnableOption "cnwd node self-recovery watchdog";

    machineWatchers = lib.mkOption {
      type = lib.types.attrsOf watcherSubmodule;
      default = { };
      description = ''
        Further instances of cnwd, each watching single machines that belong to
        no cluster; the attribute name is the unit and `StateDirectory` name.
        Independent of `enable`, which is the cluster watchdog.
      '';
    };

    serviceName = lib.mkOption {
      type = lib.types.str;
      default = "cnwd";
      description = ''
        Name of the systemd service, timer, and `StateDirectory`. Override to
        preserve an existing unit name and state directory across migrations.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      description = "Package providing the `cnwd` executable (caller-supplied).";
    };

    cbrmPackage = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      default = null;
      description = "Optional package providing the `cbrm` panel CLI; added to unit `PATH` when set.";
    };

    user = lib.mkOption {
      type = lib.types.str;
      description = "System user account under which the watchdog service runs.";
    };

    home = lib.mkOption {
      type = lib.types.str;
      description = ''
        Value of `HOME` for the service environment. `cnwd` resolves relative
        `kubeconfigSecret` paths against `HOME`.
      '';
    };

    sopsAgeKeyFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional path exported as `SOPS_AGE_KEY_FILE` for unsealing the kubeconfig.";
    };

    credentialsCommand = lib.mkOption {
      type = lib.types.nullOr (lib.types.either lib.types.path lib.types.str);
      default = null;
      description = "Optional executable path or command exported as `CBRM_CREDENTIALS_CMD`.";
    };

    extraEnvironment = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Additional environment variables merged into the watchdog service environment.";
    };

    nodes = lib.mkOption {
      type = lib.types.listOf nodeSubmodule;
      default = [ ];
      description = "Cluster nodes monitored by `cnwd`. Must be non-empty when enabled.";
    };

    kubeServers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Kubernetes API server URLs tried in order. Must be non-empty when enabled.";
    };

    kubeconfigSecret = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional path to the sops-encrypted kubeconfig file (relative to `home` or absolute).";
    };

    kubeconfigExtract = lib.mkOption {
      type = lib.types.str;
      default = "[\"kubeconfig\"]";
      description = "`sops --extract` expression selecting the kubeconfig value.";
    };

    heartbeatUrl = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional external heartbeat endpoint URL.";
    };

    heartbeatToken = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional bearer token sent with heartbeat POST requests.";
    };

    logPrefix = lib.mkOption {
      type = lib.types.str;
      default = "cnwd";
      description = "Program prefix emitted on journal lines.";
    };

    clusterName = lib.mkOption {
      type = lib.types.str;
      default = "cluster";
      description = "Human-readable cluster name used in diagnostic messages.";
    };

    statusStripPrefix = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional prefix stripped from node names in status output.";
    };

    thresholds = lib.mkOption {
      type = lib.types.attrsOf lib.types.int;
      default = { };
      description = ''
        Optional threshold overrides written to the JSON `cfg` object. Allowed
        keys: `not_ready_min`, `cooldown`, `max_failed_attempts`,
        `attempt_timeout`, `stop_timeout`, `start_timeout`, `ready_timeout`,
        `poll`.
      '';
    };

    onCalendar = lib.mkOption {
      type = lib.types.str;
      default = "*:0/5";
      description = "systemd `OnCalendar=` schedule for the watchdog timer.";
    };

    randomizedDelaySec = lib.mkOption {
      type = lib.types.str;
      default = "30s";
      description = "systemd `RandomizedDelaySec=` jitter for the watchdog timer.";
    };

    timeoutStartSec = lib.mkOption {
      type = lib.types.str;
      default = "3600";
      description = "systemd `TimeoutStartSec=` bound on a single watchdog run.";
    };

    extraPath = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = [ ];
      description = "Additional packages appended to the watchdog service `PATH`.";
    };
  };

  config = lib.mkMerge [
    {
      assertions = watcherAssertions;
      systemd.services = lib.mapAttrs watcherService watchers;
      systemd.timers = lib.mapAttrs watcherTimer watchers;
    }
    (lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.nodes != [ ];
        message = "nixvps.cnwd.nodes must not be empty";
      }
      {
        assertion = cfg.kubeServers != [ ];
        message = "nixvps.cnwd.kubeServers must not be empty";
      }
      {
        assertion = lib.all (vm: vm != "") vmIds;
        message = "nixvps.cnwd.nodes: every node.vm must be non-empty";
      }
      {
        assertion = builtins.length (lib.unique vmIds) == builtins.length vmIds;
        message = "nixvps.cnwd.nodes: node.vm values must be unique";
      }
      {
        assertion = invalidThresholdKeys == [ ];
        message = "nixvps.cnwd.thresholds contains unknown key(s): ${lib.concatStringsSep ", " invalidThresholdKeys} (valid: ${lib.concatStringsSep ", " validThresholdKeys})";
      }
    ];

    systemd.services.${cfg.serviceName} = {
      description = "cnwd node self-recovery watchdog (${cfg.serviceName})";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];

      # Switch-safety invariants: never interrupt an in-flight VM stop/start
      # recovery cycle during nixos-rebuild switch.
      restartIfChanged = false;
      stopIfChanged = false;

      path = [
        cfg.package
        pkgs.kubectl
        pkgs.iputils
        pkgs.sops
        pkgs.coreutils
      ]
      ++ lib.optional (cfg.cbrmPackage != null) cfg.cbrmPackage
      ++ cfg.extraPath;

      environment = {
        HOME = cfg.home;
        CBRM_VMS = lib.concatStringsSep " " vmIds;
      }
      // lib.optionalAttrs (cfg.sopsAgeKeyFile != null) {
        SOPS_AGE_KEY_FILE = cfg.sopsAgeKeyFile;
      }
      // lib.optionalAttrs (cfg.credentialsCommand != null) {
        CBRM_CREDENTIALS_CMD = "${cfg.credentialsCommand}";
      }
      // cfg.extraEnvironment;

      serviceConfig = {
        Type = "oneshot";
        User = cfg.user;
        StateDirectory = cfg.serviceName;
        StateDirectoryMode = "0700";
        ExecStart = "${lib.getExe cfg.package} --state-dir %S/${cfg.serviceName} --config ${configFile}";
        TimeoutStartSec = cfg.timeoutStartSec;
        AmbientCapabilities = [ "CAP_NET_RAW" ];
        CapabilityBoundingSet = [ "CAP_NET_RAW" ];
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = "read-only";
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
          "AF_NETLINK"
        ];
        Nice = 10;
      };
    };

    systemd.timers.${cfg.serviceName} = {
      description = "Timer for ${cfg.serviceName}";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.onCalendar;
        RandomizedDelaySec = cfg.randomizedDelaySec;
        Persistent = false;
      };
    };
  })
  ];
}

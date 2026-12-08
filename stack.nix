{ config, lib, pkgs, ... }:

# Speedtest Tracker from nixpkgs, served by nginx and PHP-FPM, with its queue
# worker, minutely scheduler and SQLite database.
#
# State layout in /var/lib/speedtest-tracker:
#   storage/database/database.sqlite  results, users, settings and job queue
#   app-key                           Laravel APP_KEY, made at the first start
#   first-admin-password              initial admin password when ADMIN_PASSWORD is unset
#   storage/app                       exports and uploaded files
#   storage/framework, storage/logs, cache and .config are made again.

let
  dataDir = "/var/lib/speedtest-tracker";
  dumpDir = "/var/backup/speedtest-tracker";
  port = 8080;

  app = pkgs.speedtest-tracker.override { inherit dataDir; };
  php = app.phpPackage;
  artisan = "${app}/artisan";
  envFile = "/run/speedtest-tracker/env";
  dbFile = "${dataDir}/storage/database/database.sqlite";
  appKeyFile = "${dataDir}/app-key";
  firstAdminPasswordFile = "${dataDir}/first-admin-password";
  tz = config.time.timeZone or "UTC";

  # Runs as root in speedtest-tracker-setup.service before phpfpm-speedtest-tracker:
  # creates state directories, generates APP_KEY on first start, writes the
  # runtime environment file, initializes and migrates the SQLite database
  # (creating the initial admin account on first boot), and warms Laravel's
  # caches without leaking ADMIN_PASSWORD into cached config.
  setup = pkgs.writeShellScript "speedtest-tracker-setup" ''
    set -eu
    umask 077

    value() {
      if [ -s "/run/secrets/$1" ]; then
        cat "/run/secrets/$1"
      fi
    }

    write_systemd_env() {
      local key="$1" val="$2"
      val=''${val//\\/\\\\}
      val=''${val//\"/\\\"}
      printf '%s="%s"\n' "$key" "$val"
    }

    install -d -m 0750 -o speedtest-tracker -g speedtest-tracker \
      ${dataDir} \
      ${dataDir}/cache \
      ${dataDir}/storage \
      ${dataDir}/storage/app \
      ${dataDir}/storage/database \
      ${dataDir}/storage/framework \
      ${dataDir}/storage/framework/cache \
      ${dataDir}/storage/framework/cache/data \
      ${dataDir}/storage/framework/sessions \
      ${dataDir}/storage/framework/views \
      ${dataDir}/storage/logs

    if [ ! -s ${appKeyFile} ]; then
      printf 'base64:%s\n' "$(${pkgs.openssl}/bin/openssl rand -base64 32 | tr -d '\n')" > ${appKeyFile}.tmp
      chown speedtest-tracker:speedtest-tracker ${appKeyFile}.tmp
      chmod 0400 ${appKeyFile}.tmp
      mv ${appKeyFile}.tmp ${appKeyFile}
    fi
    app_key=$(tr -d '\r\n' < ${appKeyFile})

    domain=$(value HOMELAB_DOMAIN)
    if [ -n "$domain" ]; then
      app_url="https://speedtest.$domain"
      force_https="true"
    else
      app_url="http://localhost:${toString port}"
      force_https="false"
    fi

    schedule=$(value SPEEDTEST_SCHEDULE)
    servers=$(value SPEEDTEST_SERVERS)
    prune=$(value PRUNE_RESULTS_OLDER_THAN)
    public_dashboard=$(value PUBLIC_DASHBOARD)

    install -d -m 0755 /run/speedtest-tracker
    {
      write_systemd_env APP_NAME "Speedtest Tracker"
      write_systemd_env APP_ENV "production"
      write_systemd_env APP_DEBUG "false"
      write_systemd_env APP_URL "$app_url"
      write_systemd_env FORCE_HTTPS "$force_https"
      write_systemd_env APP_KEY "$app_key"
      write_systemd_env APP_TIMEZONE "${tz}"
      write_systemd_env DISPLAY_TIMEZONE "${tz}"
      write_systemd_env DB_CONNECTION "sqlite"
      write_systemd_env DB_DATABASE "${dbFile}"
      write_systemd_env CACHE_STORE "database"
      write_systemd_env SESSION_DRIVER "cookie"
      write_systemd_env SESSION_SECURE_COOKIE "$force_https"
      write_systemd_env QUEUE_CONNECTION "database"
      write_systemd_env LOG_CHANNEL "syslog"
      write_systemd_env LOG_LEVEL "warning"
      if [ -n "$schedule" ]; then
        write_systemd_env SPEEDTEST_SCHEDULE "$schedule"
      fi
      if [ -n "$servers" ]; then
        write_systemd_env SPEEDTEST_SERVERS "$servers"
      fi
      if [ -n "$prune" ]; then
        write_systemd_env PRUNE_RESULTS_OLDER_THAN "$prune"
      fi
      if [ -n "$public_dashboard" ]; then
        write_systemd_env PUBLIC_DASHBOARD "$public_dashboard"
      fi
    } > ${envFile}.new
    chown root:speedtest-tracker ${envFile}.new
    chmod 0640 ${envFile}.new
    mv ${envFile}.new ${envFile}

    extra_env=()
    if [ -n "$schedule" ]; then
      extra_env+=("SPEEDTEST_SCHEDULE=$schedule")
    fi
    if [ -n "$servers" ]; then
      extra_env+=("SPEEDTEST_SERVERS=$servers")
    fi
    if [ -n "$prune" ]; then
      extra_env+=("PRUNE_RESULTS_OLDER_THAN=$prune")
    fi
    if [ -n "$public_dashboard" ]; then
      extra_env+=("PUBLIC_DASHBOARD=$public_dashboard")
    fi

    run_as_app() {
      ${pkgs.util-linux}/bin/setpriv --reuid=speedtest-tracker --regid=speedtest-tracker --init-groups \
        env -i \
          PATH="${pkgs.ookla-speedtest}/bin:${pkgs.sqlite}/bin:/run/current-system/sw/bin" \
          HOME="${dataDir}" \
          APP_NAME="Speedtest Tracker" \
          APP_ENV="production" \
          APP_DEBUG="false" \
          APP_URL="$app_url" \
          FORCE_HTTPS="$force_https" \
          APP_KEY="$app_key" \
          APP_TIMEZONE="${tz}" \
          DISPLAY_TIMEZONE="${tz}" \
          DB_CONNECTION="sqlite" \
          DB_DATABASE="${dbFile}" \
          CACHE_STORE="database" \
          SESSION_DRIVER="cookie" \
          SESSION_SECURE_COOKIE="$force_https" \
          QUEUE_CONNECTION="database" \
          LOG_CHANNEL="syslog" \
          LOG_LEVEL="warning" \
          ''${extra_env[@]+"''${extra_env[@]}"} \
          "$@"
    }

    if [ ! -f "${dbFile}" ]; then
      install -m 0640 -o speedtest-tracker -g speedtest-tracker /dev/null "${dbFile}"
    fi
    run_as_app ${pkgs.sqlite}/bin/sqlite3 "${dbFile}" "PRAGMA journal_mode=WAL;" >/dev/null

    has_users=$(run_as_app ${pkgs.sqlite}/bin/sqlite3 "${dbFile}" \
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name='users';" || true)

    rm -f ${dataDir}/cache/*.php
    cd ${app}
    run_as_app ${php}/bin/php ${artisan} package:discover --no-interaction

    if [ -z "$has_users" ]; then
      admin_email=$(value ADMIN_EMAIL)
      if [ -z "$admin_email" ]; then
        admin_email="admin@example.com"
      fi
      generated_pw=""
      if [ -s /run/secrets/ADMIN_PASSWORD ]; then
        admin_password=$(cat /run/secrets/ADMIN_PASSWORD)
      else
        admin_password=$(${pkgs.openssl}/bin/openssl rand -base64 18 | tr -d '\n')
        generated_pw=1
      fi
      run_as_app env \
        "ADMIN_EMAIL=$admin_email" \
        "ADMIN_PASSWORD=$admin_password" \
        ${php}/bin/php ${artisan} migrate --force --no-interaction
      if [ -n "$generated_pw" ]; then
        printf '%s\n' "$admin_password" > ${firstAdminPasswordFile}.tmp
        chown root:root ${firstAdminPasswordFile}.tmp
        chmod 0600 ${firstAdminPasswordFile}.tmp
        mv ${firstAdminPasswordFile}.tmp ${firstAdminPasswordFile}
      fi
    else
      run_as_app ${php}/bin/php ${artisan} migrate --force --no-interaction
    fi

    run_as_app ${php}/bin/php ${artisan} optimize:clear --no-interaction
    run_as_app ${php}/bin/php ${artisan} view:cache --no-interaction
    run_as_app ${php}/bin/php ${artisan} config:cache --no-interaction
  '';

  # Online SQLite backup so a backup run never reads the live database mid-write.
  dumpDb = pkgs.writeShellScript "speedtest-tracker-dump" ''
    set -eu
    install -d -m 0700 ${dumpDir}
    if [ ! -f "${dbFile}" ]; then
      echo "no database yet"
      exit 0
    fi
    rm -f ${dumpDir}/database.sqlite.new
    ${pkgs.sqlite}/bin/sqlite3 "${dbFile}" ".backup '${dumpDir}/database.sqlite.new'"
    mv ${dumpDir}/database.sqlite.new ${dumpDir}/database.sqlite
  '';
in
{
  nixpkgs.config.allowUnfreePredicate = pkg: builtins.elem (lib.getName pkg) [ "ookla-speedtest" ];

  users.users.speedtest-tracker = {
    isSystemUser = true;
    group = "speedtest-tracker";
    home = dataDir;
  };
  users.groups.speedtest-tracker = { };

  environment.systemPackages = [
    pkgs.ookla-speedtest
    pkgs.sqlite
  ];

  services.phpfpm.pools.speedtest-tracker = {
    user = "speedtest-tracker";
    group = "speedtest-tracker";
    phpPackage = php;
    phpOptions = {
      log_errors = "on";
    };
    settings = {
      "listen.owner" = config.services.nginx.user;
      "listen.group" = config.services.nginx.group;
      "listen.mode" = "0660";
      "pm" = "dynamic";
      "pm.max_children" = 16;
      "pm.start_servers" = 2;
      "pm.min_spare_servers" = 1;
      "pm.max_spare_servers" = 4;
      "pm.max_requests" = 500;
      "clear_env" = "no";
    };
  };

  systemd.services.speedtest-tracker-setup = {
    description = "Prepare Speedtest Tracker state, environment and database";
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    before = [ "phpfpm-speedtest-tracker.service" ];
    requiredBy = [ "phpfpm-speedtest-tracker.service" ];
    partOf = [ "phpfpm-speedtest-tracker.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = setup;
    };
  };

  systemd.services.phpfpm-speedtest-tracker = {
    requires = [ "speedtest-tracker-setup.service" ];
    after = [ "speedtest-tracker-setup.service" ];
    wants = [
      "speedtest-tracker-queue-worker.service"
      "speedtest-tracker-scheduler.timer"
    ];
    serviceConfig = {
      EnvironmentFile = envFile;
    };
  };

  systemd.services.speedtest-tracker-queue-worker = {
    description = "Speedtest Tracker queue worker";
    after = [ "phpfpm-speedtest-tracker.service" ];
    requires = [ "phpfpm-speedtest-tracker.service" ];
    partOf = [ "phpfpm-speedtest-tracker.service" ];
    wantedBy = [ "multi-user.target" ];
    path = [ pkgs.ookla-speedtest ];
    serviceConfig = {
      Type = "simple";
      User = "speedtest-tracker";
      Group = "speedtest-tracker";
      WorkingDirectory = app;
      EnvironmentFile = envFile;
      ExecStart = "${php}/bin/php ${artisan} queue:work --sleep=3 --tries=3";
      Restart = "always";
      RestartSec = 5;
    };
  };

  systemd.services.speedtest-tracker-scheduler = {
    description = "Speedtest Tracker scheduler";
    after = [ "phpfpm-speedtest-tracker.service" ];
    requisite = [ "phpfpm-speedtest-tracker.service" ];
    path = [ pkgs.ookla-speedtest ];
    serviceConfig = {
      Type = "oneshot";
      User = "speedtest-tracker";
      Group = "speedtest-tracker";
      WorkingDirectory = app;
      EnvironmentFile = envFile;
      ExecStart = "${php}/bin/php ${artisan} schedule:run";
    };
  };

  systemd.timers.speedtest-tracker-scheduler = {
    description = "Speedtest Tracker scheduler timer";
    after = [ "phpfpm-speedtest-tracker.service" ];
    partOf = [ "phpfpm-speedtest-tracker.service" ];
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "minutely";
      Persistent = true;
    };
  };

  services.nginx = {
    enable = true;
    recommendedOptimisation = true;
    recommendedGzipSettings = true;
    virtualHosts.speedtest-tracker = {
      default = true;
      listen = [ { addr = "0.0.0.0"; inherit port; } ];
      root = "${app}/public";
      extraConfig = ''
        index index.php;
        sendfile off;
      '';
      locations = {
        "/" = {
          tryFiles = "$uri $uri/ /index.php?$query_string";
        };
        "~ \\.php$" = {
          extraConfig = ''
            fastcgi_split_path_info ^(.+\.php)(/.+)$;
            fastcgi_pass unix:${config.services.phpfpm.pools.speedtest-tracker.socket};
            include ${config.services.nginx.package}/conf/fastcgi_params;
            fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;
            fastcgi_param PATH_INFO $fastcgi_path_info;
            fastcgi_param modHeadersAvailable true;
          '';
        };
        "~ \\.(js|css|gif|png|ico|jpg|jpeg|svg|woff2?)$" = {
          extraConfig = "expires 365d;";
        };
      };
    };
  };

  systemd.services.speedtest-tracker-dump = {
    description = "Copy Speedtest Tracker's database for a backup";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = dumpDb;
    };
  };
}

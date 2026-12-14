{
  stdenv,
  lib,
  pkgs,
  writeShellScript,
  databaseConn,
  postgresqlClient,
  ...
}:
let
  # As the teslamate user, so peer authentication works on the local socket.
  conn = lib.escapeShellArg databaseConn;
  backup = writeShellScript "teslamate-backup" ''
    set -euo pipefail
    : ''${1?' Please specify a file to save backup'}
    sudo -u teslamate ${lib.getExe' postgresqlClient "pg_dump"} -d ${conn} > "$1"
  '';
  restore = writeShellScript "teslamate-restore" ''
    set -euo pipefail
    : ''${1?' Please specify a file to restore from'}

    # Stop the teslamate service to avoid write conflicts; start it again on
    # any exit, as a failed restore rolls back and leaves the data unchanged.
    trap 'systemctl start teslamate.service' EXIT
    systemctl stop teslamate.service

    # Drop existing data, reinitialize and restore in a single transaction.
    # The shell opens the dump, so a missing file fails before anything runs.
    sudo -u teslamate ${lib.getExe' postgresqlClient "psql"} -X -1 -v ON_ERROR_STOP=1 -d ${conn} -c "
      DROP SCHEMA IF EXISTS public cascade;
      DROP SCHEMA IF EXISTS private CASCADE;
      CREATE SCHEMA public;
      CREATE EXTENSION cube WITH SCHEMA public;
      CREATE EXTENSION earthdistance WITH SCHEMA public;
    " -f - < "$1"
  '';
in
stdenv.mkDerivation {
  pname = "teslamate-backup";
  version = "0.1.0";
  src = ./.;

  phases = [ "installPhase" ];

  installPhase = ''
    mkdir -p $out/bin
    ln -s ${backup} $out/bin/teslamate-backup
    ln -s ${restore} $out/bin/teslamate-restore
  '';
}

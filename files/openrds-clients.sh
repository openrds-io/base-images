# shellcheck shell=sh
# OpenRDS base image: the engine clients that are not in /usr/bin, on PATH for every login shell.
# (Oracle Instant Client's libraries are found through /etc/ld.so.conf.d/openrds-oracle.conf.)
for d in /opt/oracle/instantclient /opt/sqlcmd/bin; do
  case ":$PATH:" in
    *":$d:"*) ;;
    *) [ -d "$d" ] && PATH="$PATH:$d" ;;
  esac
done
export PATH

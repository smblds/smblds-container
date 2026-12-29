#!/bin/sh
#
# Copyright (c) 2022-2026  Robert Scheck <robert@fedoraproject.org>
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <https://www.gnu.org/licenses/>.
#

# shellcheck shell=busybox
set -e ${DEBUG:+-x}

REALM="${REALM:-SAMDOM.EXAMPLE.COM}"
DOMAIN="$(echo "${DOMAIN:-SAMDOM}" | sed -e 's/[^A-Z0-9]//gi')"
ADMINPASS="${ADMINPASS:-Passw0rd}"
INSECURE_LDAP="${INSECURE_LDAP:-false}"
INSECURE_PASSWORDSETTINGS="${INSECURE_PASSWORDSETTINGS:-false}"
SERVER_SERVICES="${SERVER_SERVICES:-ldap cldap}"
BASEDN="$(echo "${REALM}" | tr '[:upper:]' '[:lower:]')"
BASEDN="DC=${BASEDN//./,DC=}"

# Catch container interruption signals to remove hint file for health script
cleanup() {
  rm -f /tmp/samba.daemon-expected
}
trap cleanup INT TERM

# Set option in [global] section of smb.conf (or remove it, if value is empty)
configure() {
  sed -e '/^\[global\]/,/^\[/{/^[[:space:]]*'"$1"'[[:space:]]*=/d;}' \
      ${2:+-e '/^\[global\]/a\\t'"$1 = $2"} \
      -i /etc/samba/smb.conf
}

# Provision default Samba AD non-interactively
if [ ! -f /etc/samba/smb.conf ]; then
  samba-tool domain provision \
    --realm="$(echo "${REALM}" | tr '[:lower:]' '[:upper:]')" \
    --domain="$(echo "${DOMAIN:0:15}" | tr '[:lower:]' '[:upper:]')" \
    --adminpass="${ADMINPASS}"
fi

# Disable all unused server services
configure "server services" "${SERVER_SERVICES}"

# Disable NetBIOS and printing support
configure "disable netbios" "yes"
configure "load printers" "no"

# Disable default DNS forwarding
configure "dns forwarder" ""

# Disable mandatory LDAP encryption (if requested)
case "${INSECURE_LDAP}" in
  1|y*|Y*|t*|T*)
    configure "ldap server require strong auth" "no"
    ;;
  *)
    configure "ldap server require strong auth" ""
    ;;
esac

# Weaken Samba password settings (if requested)
case "${INSECURE_PASSWORDSETTINGS}" in
  1|y*|Y*|t*|T*)
    samba-tool domain passwordsettings set \
      --complexity=off \
      --min-pwd-length=0 \
      --min-pwd-age=0 \
      --max-pwd-age=0
    ;;
esac

# Install custom SSL/TLS certificate (if provided)
if [ -f /etc/ssl/samba/key.pem ]; then
  # BusyBox's "install -p" also preserves the owner, thus -o/-g are required
  install -p -o root -g root -m 0644 /etc/ssl/samba/cert.pem \
    /var/lib/samba/private/tls/cert.pem
  # Samba requires a CA file, thus fall back to the certificate itself
  [ -f /etc/ssl/samba/ca.pem ] && ca=ca.pem || ca=cert.pem
  install -p -o root -g root -m 0644 "/etc/ssl/samba/${ca}" \
    /var/lib/samba/private/tls/ca.pem
  install -p -o root -g root -m 0600 /etc/ssl/samba/key.pem \
    /var/lib/samba/private/tls/key.pem
fi

# Write default OpenLDAP client configuration
if [ ! -f /root/.ldaprc ]; then
  cat > /root/.ldaprc <<EOF
URI ldaps://localhost
TLS_REQCERT never
VERSION 3
BASE ${BASEDN}
BINDDN CN=Administrator,CN=Users,${BASEDN}
EOF
  chmod 0600 /root/.ldaprc
fi

# Write password of Samba 'Administrator' user
if [ ! -f /root/.ldappass ]; then
  echo -n "${ADMINPASS}" > /root/.ldappass
  chmod 0600 /root/.ldappass
fi

# Write default ldapvi configuration
if [ ! -f /root/.ldapvirc ]; then
  cat > /root/.ldapvirc <<EOF
profile default
host: ldaps://localhost
user: CN=Administrator,CN=Users,${BASEDN}
password: ${ADMINPASS}
base: ${BASEDN}
tls: never
EOF
  chmod 0600 /root/.ldapvirc
fi

# Write authorized_keys, then start Dropbear SSH
if [ -n "${SSH_AUTHORIZED_KEYS}" ]; then
  mkdir -p /root/.ssh/
  chmod 0700 /root/.ssh/
  echo -e "${SSH_AUTHORIZED_KEYS}" >> /root/.ssh/authorized_keys
  chmod 0600 /root/.ssh/authorized_keys
  pidof dropbear > /dev/null || dropbear -R
fi

# Run optional entrypoint scripts
for entrypoint in /entrypoint.d/*; do
  if [ -e "${entrypoint}" ]; then
    if [ -x "${entrypoint}" ]; then
      echo "Launching ${entrypoint}"
      "${entrypoint}"
    else
      echo "Ignoring ${entrypoint}, not executable"
    fi
  fi
done

# Start Samba (either as main or forking process)
if [ $# -eq 0 ]; then
  pidof samba > /dev/null || {
    touch /tmp/samba.daemon-expected && exec samba --interactive
  }
else
  pidof samba > /dev/null || {
    touch /tmp/samba.daemon-expected && samba
  }
fi

# Default to run whatever the user wanted, e.g. "sh"
exec "$@"

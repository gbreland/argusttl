Name:           argusttl
Version:        1.0.0
Release:        1%{?dist}
Summary:        Website health monitor with TTL checks and pluggable notifiers
License:        MIT
URL:            https://argusttl.com
BuildArch:      noarch
Requires:       bash, curl, python3, cronie, util-linux, findutils, gawk, coreutils, shadow-utils

%description
ArgusTTL discovers health/argusttl.config files and checks each URL.
Alerts go to Bark, email, and custom programs.

%install
mkdir -p %{buildroot}/usr/sbin
mkdir -p %{buildroot}/usr/bin
mkdir -p %{buildroot}/usr/lib/argusttl/notifiers
mkdir -p %{buildroot}/usr/share/argusttl
mkdir -p %{buildroot}/usr/lib/tmpfiles.d
mkdir -p %{buildroot}/etc/cron.d
install -m 0755 %{_sourcedir}/argusttl.sh %{buildroot}/usr/sbin/argusttl
install -m 0755 %{_sourcedir}/engine.py %{buildroot}/usr/lib/argusttl/engine.py
install -m 0755 %{_sourcedir}/bark %{buildroot}/usr/lib/argusttl/notifiers/bark
install -m 0755 %{_sourcedir}/email %{buildroot}/usr/lib/argusttl/notifiers/email
install -m 0644 %{_sourcedir}/icon.png %{buildroot}/usr/share/argusttl/icon.png
install -m 0644 %{_sourcedir}/config.json.example %{buildroot}/usr/share/argusttl/config.json.example
install -m 0644 %{_sourcedir}/argusttl.config.example %{buildroot}/usr/share/argusttl/argusttl.config.example
install -m 0644 %{_sourcedir}/argusttl.conf %{buildroot}/usr/lib/tmpfiles.d/argusttl.conf
cat > %{buildroot}/etc/cron.d/argusttl <<'CRON'
SHELL=/bin/bash
PATH=/usr/sbin:/usr/bin:/sbin:/bin
MAILTO=""
* * * * * argusttl flock -n /run/lock/argusttl.lock timeout -k 50s 300s /usr/sbin/argusttl --quiet >/dev/null 2>&1
CRON
ln -s /usr/sbin/argusttl %{buildroot}/usr/bin/argusttl

%files
/usr/sbin/argusttl
/usr/bin/argusttl
/usr/lib/argusttl/engine.py
/usr/lib/argusttl/notifiers/bark
/usr/lib/argusttl/notifiers/email
/usr/share/argusttl/icon.png
/usr/share/argusttl/config.json.example
/usr/share/argusttl/argusttl.config.example
/usr/lib/tmpfiles.d/argusttl.conf
%config(noreplace) /etc/cron.d/argusttl

%post
getent group argusttl >/dev/null || groupadd -r argusttl
getent passwd argusttl >/dev/null || useradd -r -g argusttl -d /var/lib/argusttl -s /sbin/nologin argusttl
mkdir -p /etc/argusttl/notifiers.d /var/lib/argusttl/sites /var/log/argusttl
chown root:argusttl /etc/argusttl /etc/argusttl/notifiers.d /var/lib/argusttl /var/log/argusttl
chmod 0750 /etc/argusttl /etc/argusttl/notifiers.d /var/lib/argusttl /var/log/argusttl
chown argusttl:argusttl /var/lib/argusttl/sites
chmod 0700 /var/lib/argusttl/sites
if [ ! -f /etc/argusttl/config.json ]; then
  python3 - <<'PY'
import json, pathlib, secrets
src = pathlib.Path("/usr/share/argusttl/config.json.example")
data = json.loads(src.read_text())
data["health_hash"] = secrets.token_hex(32)
path = pathlib.Path("/etc/argusttl/config.json")
path.write_text(json.dumps(data, indent=4) + "\n")
PY
  chown root:argusttl /etc/argusttl/config.json
  chmod 0640 /etc/argusttl/config.json
fi
touch /run/lock/argusttl.lock
chown root:argusttl /run/lock/argusttl.lock
chmod 0660 /run/lock/argusttl.lock
systemd-tmpfiles --create /usr/lib/tmpfiles.d/argusttl.conf >/dev/null 2>&1 || true
systemctl enable --now crond >/dev/null 2>&1 || true
echo "Edit /etc/argusttl/config.json and add Bark device keys to DefaultGroup."

%preun
if [ "$1" = 0 ]; then
  rm -f /etc/cron.d/argusttl
fi

%postun
if [ "$1" = 0 ]; then
  rm -rf /var/lib/argusttl /var/log/argusttl /run/lock/argusttl.lock /usr/lib/tmpfiles.d/argusttl.conf
  rm -f /usr/sbin/argusttl /usr/bin/argusttl
fi

%changelog
* Fri Dec 25 2026 ArgusTTL <noreply@argusttl.com> - 1.0.0-1
- Initial release

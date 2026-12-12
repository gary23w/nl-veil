#!/bin/bash
# Use clean, disposable distribution containers, never a developer's machine.
set -euo pipefail
[ "${GITHUB_ACTIONS:-}" = true ] && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ] && [ "$(id -u)" = 0 ] || exit 2
url=https://gary23w.github.io/agent-garrett-linux
get_verified() {
  curl --retry 3 --proto '=https' --proto-redir '=https' -fsSL "$url/$1" -o "$1"
  echo "$2  $1" | sha256sum -c -
}

if command -v pacman >/dev/null; then
  pacman -Syu --noconfirm --needed python
  get_verified agent-garrett-linux.asc 526d046a6a3aeaa0b941f50b76fa3112274544527edeb7a701f6b1054ad435c3
  # The official base container ships the Arch keyring without a local owner key.
  pacman-key --init
  pacman-key --add agent-garrett-linux.asc
  pacman-key --lsign-key E6A21C1CF0EBAA4E35ED1F6912B6DBA030A69177
  cat >> /etc/pacman.conf <<'REPO'

[agent-garrett]
SigLevel = Required
Server = https://gary23w.github.io/agent-garrett-linux/arch/$arch
REPO
  pacman -Syu --noconfirm
  pacman -Si agent-garrett/agent-garrett-bin
  install_cmd=(pacman -S --noconfirm agent-garrett/agent-garrett-bin)
  remove_cmd=(pacman -R --noconfirm agent-garrett-bin)
elif command -v apt-get >/dev/null; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -qy --no-install-recommends ca-certificates curl python3
  get_verified agent-garrett.sources 27d36c04631d556760a220de5bd76ef31e19a2b096bf1085a1750a34ebc57cc9
  install -m 0644 agent-garrett.sources /etc/apt/sources.list.d/agent-garrett.sources
  apt-get update -o APT::Update::Error-Mode=any
  apt-cache policy agent-garrett
  install_cmd=(apt-get install -y --no-install-recommends agent-garrett)
  remove_cmd=(apt-get remove -y agent-garrett)
else
  if command -v zypper >/dev/null; then
    zypper --non-interactive install --no-recommends python3 curl gawk
    repo=/etc/zypp/repos.d/agent-garrett.repo
    install_cmd=(zypper --non-interactive install --no-recommends agent-garrett)
    remove_cmd=(zypper --non-interactive remove agent-garrett)
  else
    dnf -y install python3
    repo=/etc/yum.repos.d/agent-garrett.repo
    install_cmd=(dnf -y install agent-garrett)
    remove_cmd=(dnf -y remove agent-garrett)
  fi
  get_verified agent-garrett.repo 3dc1c4cba3eb52cd245f98939cc73d65cff21790838c4c12763f2efd0fdbb563
  get_verified agent-garrett-linux.asc 526d046a6a3aeaa0b941f50b76fa3112274544527edeb7a701f6b1054ad435c3
  rpm --import agent-garrett-linux.asc
  install -m 0644 agent-garrett.repo "$repo"
  if command -v zypper >/dev/null; then
    zypper --non-interactive refresh agent-garrett
  fi
fi

export HOME="$RUNNER_TEMP/Repository test"
profile="$HOME/.local/share/garrett/data"
mkdir -p "$profile"
echo preserved > "$profile/state"
for cycle in 1 2; do
  "${install_cmd[@]}"
  if command -v pacman >/dev/null; then
    test "$(pacman -Q agent-garrett-bin)" = 'agent-garrett-bin 1.1.51-1'
  elif command -v dpkg-query >/dev/null; then
    test "$(dpkg-query -W -f='${Version} ${Architecture}' agent-garrett)" = "1.1.51 $(dpkg --print-architecture)"
  else
    test "$(rpm -q --queryformat '%{VERSION}-%{RELEASE} %{ARCH}' agent-garrett)" = "1.1.51-2 $(uname -m)"
  fi
  python3 packaging/dist/smoke-managed.py /usr/bin/agent-garrett 1.1.51
  "${remove_cmd[@]}"
  test ! -e /usr/bin/agent-garrett
  grep -qx preserved "$profile/state"
  echo "PASS repository install, CPU, launch, removal and saved profile, cycle $cycle"
done

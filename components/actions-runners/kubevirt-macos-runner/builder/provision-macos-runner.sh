#!/usr/bin/env bash
set -euo pipefail

# Provision a baked macOS x86_64 KubeVirt runner image for Vikaspogu/t3code Orbit releases.

RUNNER_USER="${RUNNER_USER:-runner}"
RUNNER_HOME="/Users/${RUNNER_USER}"
RUNNER_VERSION="2.336.0"
RUNNER_SHA256="f79c43232761ca495fc18df550bb2865aa99984b37c173c0aa1f8c09d0d548fe"
XCODE_APP="/Applications/Xcode_26.3.app"
XCODE_XIP="${XCODE_XIP:-${RUNNER_HOME}/Downloads/Xcode_26.3_Universal.xip}"

if [[ ! "${RUNNER_USER}" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
  printf 'ERROR: invalid RUNNER_USER: %s\n' "${RUNNER_USER}" >&2
  exit 1
fi
if [[ "$(uname -s)" != "Darwin" ]]; then
  printf 'ERROR: run this script inside the macOS guest VM.\n' >&2
  exit 1
fi

if [[ "$(id -un)" != "${RUNNER_USER}" ]]; then
  printf 'ERROR: run this script as %s (current user: %s).\n' "${RUNNER_USER}" "$(id -un)" >&2
  exit 1
fi

printf '==> Caching sudo credentials...\n'
sudo -v

printf '==> Configuring passwordless sudo for %s...\n' "${RUNNER_USER}"
printf '%s ALL=(ALL) NOPASSWD: ALL\n' "${RUNNER_USER}" | sudo tee "/etc/sudoers.d/${RUNNER_USER}" >/dev/null
sudo chmod 0440 "/etc/sudoers.d/${RUNNER_USER}"
sudo visudo -cf "/etc/sudoers.d/${RUNNER_USER}"

printf '==> Disabling sleep and background OS updates...\n'
sudo pmset -a sleep 0 displaysleep 0 disksleep 0 autorestart 0
sudo defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticCheckEnabled -bool false
sudo defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticDownload -bool false
sudo defaults write /Library/Preferences/com.apple.commerce AutoUpdate -bool false

if [[ ! -d "${XCODE_APP}" ]]; then
  if [[ ! -f "${XCODE_XIP}" ]]; then
    printf 'ERROR: %s not found and %s is missing. Copy Xcode_26.3_Universal.xip first.\n' "${XCODE_APP}" "${XCODE_XIP}" >&2
    exit 1
  fi
  printf '==> Extracting %s (this takes 10-20 minutes)...\n' "${XCODE_XIP}"
  extract_dir="$(mktemp -d "${RUNNER_HOME}/Downloads/xcode-extract.XXXXXX")"
  trap 'rm -rf -- "${extract_dir}"' EXIT
  (cd "${extract_dir}" && xip -x "${XCODE_XIP}")
  sudo mv "${extract_dir}/Xcode.app" "${XCODE_APP}"
  rm -rf -- "${extract_dir}"
  rm -f -- "${XCODE_XIP}"
fi

printf '==> Activating %s...\n' "${XCODE_APP}"
sudo xcode-select -s "${XCODE_APP}/Contents/Developer"
sudo xcodebuild -license accept
sudo xcodebuild -runFirstLaunch

export PATH="/usr/local/bin:/opt/homebrew/bin:${RUNNER_HOME}/.cargo/bin:${PATH}"

if ! command -v brew >/dev/null 2>&1; then
  printf '==> Installing Homebrew...\n'
  NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
fi

eval "$(brew shellenv)"

printf '==> Installing base build tools via Homebrew...\n'
brew install git jq gh node

if ! command -v rustup >/dev/null 2>&1; then
  printf '==> Installing rustup...\n'
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --default-toolchain stable
fi

# shellcheck source=/dev/null
source "${RUNNER_HOME}/.cargo/env"
printf '==> Adding aarch64-apple-darwin Rust target...\n'
rustup target add aarch64-apple-darwin

printf '==> Installing GitHub Actions runner v%s...\n' "${RUNNER_VERSION}"
sudo mkdir -p /opt/runner
sudo chown "${RUNNER_USER}:staff" /opt/runner
runner_tgz="/tmp/actions-runner-osx-x64-${RUNNER_VERSION}.tar.gz"
curl --fail --location --proto '=https' --tlsv1.2 \
  --output "${runner_tgz}" \
  "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-osx-x64-${RUNNER_VERSION}.tar.gz"
printf '%s  %s\n' "${RUNNER_SHA256}" "${runner_tgz}" | shasum -a 256 -c
tar -xzf "${runner_tgz}" -C /opt/runner
rm -f -- "${runner_tgz}"
sudo chown -R "${RUNNER_USER}:staff" /opt/runner

printf '==> Installing ephemeral runner launcher and LaunchDaemon...\n'
{
  printf '#!/usr/bin/env bash\n'
  printf 'set -euo pipefail\n\n'
  printf 'RUNNER_USER=%q\n' "${RUNNER_USER}"
  cat <<'EOF'
export PATH="/usr/local/bin:/opt/homebrew/bin:/Users/${RUNNER_USER}/.cargo/bin:/usr/bin:/bin:/usr/sbin:/sbin"
RUNNER_INFO=""

for _ in $(seq 1 60); do
  for candidate in /Volumes/*/runner-info.json; do
    if [[ -f "${candidate}" ]]; then
      RUNNER_INFO="${candidate}"
      break 2
    fi
  done
  sleep 1
done

# Exit without shutting down when no runner-info ISO is attached so maintenance boots stay interactive.
if [[ -z "${RUNNER_INFO}" ]]; then
  printf 'start-ephemeral: no runner-info.json volume found after 60s; assuming maintenance boot.\n'
  exit 0
fi

cleanup() {
  printf 'start-ephemeral: powering off ephemeral runner VM.\n'
  /sbin/shutdown -h now
}
trap cleanup EXIT

JITCONFIG="$(jq -r '.jitconfig // empty' "${RUNNER_INFO}")"
if [[ -z "${JITCONFIG}" ]]; then
  printf 'start-ephemeral: runner-info.json missing .jitconfig\n' >&2
  exit 1
fi

printf 'start-ephemeral: starting ephemeral GitHub Actions runner...\n'
cd /opt/runner
sudo -u "${RUNNER_USER}" -H env \
  HOME="/Users/${RUNNER_USER}" \
  PATH="/usr/local/bin:/opt/homebrew/bin:/Users/${RUNNER_USER}/.cargo/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
  /opt/runner/run.sh --jitconfig "${JITCONFIG}"
EOF
} | sudo tee /opt/runner/start-ephemeral.sh >/dev/null
sudo chmod 0755 /opt/runner/start-ephemeral.sh
sudo chown root:wheel /opt/runner/start-ephemeral.sh

sudo tee /Library/LaunchDaemons/com.homeops.github-runner.plist >/dev/null <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.homeops.github-runner</string>
  <key>ProgramArguments</key>
  <array>
    <string>/opt/runner/start-ephemeral.sh</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>StandardOutPath</key>
  <string>/var/log/github-runner.log</string>
  <key>StandardErrorPath</key>
  <string>/var/log/github-runner.log</string>
</dict>
</plist>
EOF
sudo chmod 0644 /Library/LaunchDaemons/com.homeops.github-runner.plist
sudo chown root:wheel /Library/LaunchDaemons/com.homeops.github-runner.plist

printf '==> Cleaning caches...\n'
brew cleanup -s || true
if [[ -f "${XCODE_XIP}" ]]; then
  rm -f -- "${XCODE_XIP}"
fi

printf '\nProvisioning complete.\n'
printf 'Verify:\n'
printf '  xcodebuild -version\n'
printf '  rustup target list --installed | grep aarch64-apple-darwin\n'
printf 'Then seal the golden image by shutting down cleanly:\n'
printf '  sudo shutdown -h now\n'

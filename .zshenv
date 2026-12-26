export PATH=$HOME/.cargo/bin:$PATH
# rustup from Homebrew is keg-only: its cargo/rustc proxies live here
[[ -d /opt/homebrew/opt/rustup/bin ]] && export PATH=/opt/homebrew/opt/rustup/bin:$PATH

# Non-login, non-interactive zsh (launchd-started herdr server running `zsh -c` for keys.command)
# gets no Homebrew PATH from .zprofile, so add it here when it is missing.
if [[ -d /opt/homebrew/bin && ":$PATH:" != *":/opt/homebrew/bin:"* ]]; then
  export PATH=/opt/homebrew/bin:/opt/homebrew/sbin:$PATH
fi

# Ovis (herdr client): disable anonymous usage counts
export OVIS_TELEMETRY=0

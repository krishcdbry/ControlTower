# Control Tower

[![Latest Release](https://img.shields.io/github/v/release/krishcdbry/ControlTower?style=flat-square&color=6366f1)](https://github.com/krishcdbry/ControlTower/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/krishcdbry/ControlTower/total?style=flat-square&color=10b981)](https://github.com/krishcdbry/ControlTower/releases)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B%20(Apple%20Silicon%20%26%20Intel)-000000?style=flat-square&logo=apple&logoColor=white)](https://control-tower.dev)
[![Apple Notarized](https://img.shields.io/badge/Signed%20%26%20Notarized-Developer%20ID-22c55e?style=flat-square)](SECURITY.md)
[![License: FSL-1.1-MIT](https://img.shields.io/badge/License-FSL--1.1--MIT-blue?style=flat-square)](LICENSE)
[![Website](https://img.shields.io/badge/Website-control--tower.dev-8b7cff?style=flat-square)](https://control-tower.dev)

A unified macOS menu bar app and `ct` CLI for monitoring AI coding assistant usage, quotas, and estimated token costs across Claude, Codex, Cursor, Gemini, GitHub Copilot, and Antigravity.

<p align="center">
  <img src="https://krishcdbry.com/images/control-tower.png" alt="Control Tower" width="800">
</p>

## Supported Providers

| Provider | Auth Method | Features |
|----------|-------------|----------|
| **Claude** | OAuth/CLI | Session, Weekly, Opus limits |
| **Codex** | OAuth | Session, Weekly limits |
| **Cursor** | Browser cookies | Credits tracking |
| **Gemini** | OAuth/API Key | Pro, Flash model quotas |
| **Copilot** | GitHub CLI | Subscription status |
| **Antigravity** | Local process | Claude, Gemini Pro/Flash quotas |

## Installation

### Homebrew (Recommended)

```bash
brew tap krishcdbry/tap
brew trust krishcdbry/tap   # Homebrew 5+ requires trusting third-party taps
brew install --cask control-tower
```

On Homebrew 4 and earlier, skip the `brew trust` line.

Upgrading from an earlier version:

```bash
brew trust krishcdbry/tap   # once, if brew reports the cask as not found in source
brew upgrade --cask control-tower
```

### Manual Installation

1. Download the latest release from [Releases](https://github.com/krishcdbry/ControlTower/releases)
2. Move `Control Tower.app` to `/Applications`
3. Launch from Applications or Spotlight

### Build from Source

Requirements:
- macOS 14.0+
- Xcode 26 or later (the Command Line Tools alone cannot build the SwiftUI views)

```bash
git clone https://github.com/krishcdbry/ControlTower.git
cd ControlTower
./Scripts/compile_and_run.sh release
```

The script builds the app, signs it with your Developer ID or Apple Development
certificate when one is installed, and launches it.

## Usage

### Menu Bar

Control Tower lives in your menu bar. Click the icon to see:
- Usage overview for all enabled providers
- Quick access to provider dashboards
- Refresh button to update all providers

### CLI Tool

Control Tower includes a CLI tool `ct` for terminal usage:

```bash
# Show status of all providers
ct status

# List available providers
ct list

# Get help
ct --help
```

### Provider Setup

#### Claude
Requires Claude CLI to be installed and logged in:
```bash
# Install Claude CLI (if not already installed)
npm install -g @anthropic-ai/claude-code

# Authenticate
claude
```

Control Tower never pops up a keychain password prompt on its own. To read
Claude's usage directly (faster, and includes the 5-hour session window), click
Refresh once and choose **Always Allow**. Until then it reads usage through the
Claude CLI, which needs no keychain access.

#### Codex
Requires Codex CLI to be installed and logged in:
```bash
# Authenticate with Codex
codex
```

#### Cursor
Automatically imports cookies from supported browsers:
- Safari, Chrome, Edge, Brave, Arc, Firefox, Vivaldi, Zen

Just sign in to cursor.com in any supported browser.

#### Gemini
**Option 1: OAuth (Recommended)**
```bash
# Install Gemini CLI
npm install -g @google/gemini-cli

# Authenticate
gemini
```

**Option 2: API Key**
```bash
export GEMINI_API_KEY="your-api-key"
```

#### Copilot
Requires GitHub CLI to be installed:
```bash
# Install GitHub CLI
brew install gh

# Authenticate
gh auth login
```

#### Antigravity
Launch the Antigravity app and sign in with your Google account. Control Tower will automatically detect the running process.

## Features

- **Real-time Usage Monitoring**: Track usage limits across all AI coding assistants
- **Smart Notifications**: Get alerts when approaching quota limits
- **Multi-Account Support**: Manage multiple accounts per provider
- **Cost Tracking**: Monitor estimated costs for token-based providers
- **Analytics**: View usage trends over time
- **Quiet Hours**: Configure Do Not Disturb periods
- **Auto-refresh**: Automatic periodic usage updates

## Configuration

Preferences can be accessed from the menu bar:
- **General**: Refresh interval, launch at login
- **Providers**: Enable/disable providers, configure auth
- **Notifications**: Threshold alerts, quiet hours
- **Analytics**: Usage history, cost reports

## Requirements

- macOS 14.0 (Sonoma) or later
- Apple Silicon or Intel Mac

## Privacy

Control Tower:
- Does not collect or transmit any user data
- All credentials are stored locally in system keychain
- Only communicates with official provider APIs

## License

Source available under the [Functional Source License 1.1, MIT Future License](LICENSE)
(FSL-1.1-MIT). You can read, run, modify and share the code for any purpose
except offering a competing commercial product. Two years after each version is
released, that version is also available under the MIT License.

Versions up to and including 1.1.0 were released under the MIT License and stay
under it.

## Support

- [Issues](https://github.com/krishcdbry/ControlTower/issues)

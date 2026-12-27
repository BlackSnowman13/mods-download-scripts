# Fabric Mod Updater

Lightweight, zero-install interactive scripts to update or install Minecraft **Fabric** mods from Modrinth — no Modrinth App or Python required.

## Usage

### Linux (Bash)
Requires `curl`, `jq`, and `sha1sum` (`sudo apt install jq` / `sudo pacman -S jq` / `sudo dnf install jq`).

```bash
curl -fsSL https://raw.githubusercontent.com/BlackSnowman13/mods-download-scripts/main/update-mods.sh | bash
```

### Windows (PowerShell 5.1+)
No extra dependencies required.

```powershell
irm https://raw.githubusercontent.com/BlackSnowman13/mods-download-scripts/main/update-mods.ps1 | iex
```

#!/usr/bin/env bash

set -euo pipefail

# -------------
# Configuration
# -------------

RPM_REPOS=(
    "https://packages.microsoft.com/yumrepos/vscode/config.repo"
    "https://brave-browser-rpm-release.s3.brave.com/brave-browser.repo"
)

PACKAGES=(
    # Development toolchain
    gcc
    gcc-c++
    gcc-aarch64-linux-gnu
    qemu-user-static
    qemu-user-binfmt

    # Development utilities
    zoxide
    code 

    # LaTeX
    latexmk
    texlive-scheme-full

    # Database
    postgresql
    postgresql-server

    # Desktop applications
    steam
    brave-browser
    chromium
    keepassxc
    foliate

    # Smart card infrastructure
    pcsc-lite
    pcsc-lite-ccid
    pcsc-tools
    opensc
    opensc-libs
    nss-tools
)

VSCODE_EXTENSIONS=(
    rust-lang.rust-analyzer
    github.vscode-github-actions
    eamodio.gitlens
    ms-azuretools.vscode-docker
    ms-azuretools.vscode-containers
    mtxr.sqltools
    tamasfe.even-better-toml
    yzhang.markdown-all-in-one
    redhat.vscode-yaml
    editorconfig.editorconfig
    dbaeumer.vscode-eslint
    james-yu.latex-workshop
    shahilkumar.docxreader
)

# ------
# System
# ------

echo "==> Updating..."
sudo dnf update -y

echo "==> Installing dnf-plugins-core..."
sudo dnf install -y dnf-plugins-core

# ------------
# Repositories
# ------------

echo "==> Adding RPM repositories..."
for repo in "${RPM_REPOS[@]}"; do
    sudo dnf config-manager addrepo --from-repofile="$repo"
done

# --------
# Packages
# --------

echo "==> Installing packages..."
sudo dnf install -y "${PACKAGES[@]}"

# -------
# VS Code
# -------

echo "==> Installing VS Code extensions..."
if command -v code >/dev/null 2>&1; then
    for extension in "${VSCODE_EXTENSIONS[@]}"; do
        echo "    Installing $extension..."
        code --install-extension "$extension" --force
    done
else
    echo "WARNING: VS Code executable not found. Skipping extensions."
fi

echo "==> VS Code extensions done."

# ----------------
# Smart card setup
# ----------------

echo "==> Enabling PC/SC smart card service..."

sudo systemctl enable --now pcscd.socket

echo "==> Smart card infrastructure installed."
echo "    Reader diagnostics: pcsc_scan"
echo "    Card identification: opensc-tool -n"
echo "    PC/SC service: systemctl status pcscd.socket"


# ----
# Rust
# ----

echo "==> Installing Rust..."

if ! command -v rustup >/dev/null 2>&1; then
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y
fi

source "$HOME/.cargo/env"

if ! command -v cross >/dev/null 2>&1; then
    cargo install cross
fi

# ----------
# PostgreSQL
# ----------

if [ ! -d /var/lib/pgsql/data/base ]; then
    echo "==> Initializing PostgreSQL database..."
    sudo postgresql-setup --initdb
fi

echo "==> Enabling PostgreSQL service..."
sudo systemctl enable --now postgresql

echo "==> Configuring PostgreSQL authentication..."
PG_HBA=$(sudo -u postgres psql -Atqc "SHOW hba_file;")

echo "    Found: $PG_HBA"
sudo -u postgres psql -v ON_ERROR_STOP=1 -c "ALTER SYSTEM SET password_encryption = 'scram-sha-256';"

sudo python3 - "$PG_HBA" << 'PY'
import os
import sys
import stat
import shutil
import tempfile
from pathlib import Path

path = Path(sys.argv[1])

begin = "# BEGIN: MANAGED LOCALHOST AUTHENTICATION"
end = "# END: MANAGED LOCALHOST AUTHENTICATION"

managed = f"""{begin}
host    all    all    127.0.0.1/32    scram-sha-256
host    all    all    ::1/128         scram-sha-256
{end}
"""

content = path.read_text()

if begin in content:
    if end not in content:
        raise RuntimeError(f"Malformed managed section in {path}")
    before, remainder = content.split(begin, 1)
    _, after = remainder.split(end, 1)
    content = before + after.lstrip("\n")
    
backup = Path(str(path) + ".pre-buildhaven.bak")
if not backup.exists():
    shutil.copy2(path, backup)

new_content = managed + "\n" + content.lstrip("\n")

fd, temporary = tempfile.mkstemp(dir=path.parent)
try:
    with os.fdopen(fd, "w") as f:
        f.write(new_content)
        f.flush()
        os.fsync(f.fileno())
    metadata = path.stat()
    os.chmod(temporary, stat.S_IMODE(metadata.st_mode))
    os.chown(temporary, metadata.st_uid, metadata.st_gid)
    os.replace(temporary, path)
finally:
    if os.path.exists(temporary):
        os.unlink(temporary)

print("    localhost authentication configured in", path)
PY

sudo -u postgres psql -v ON_ERROR_STOP=1 -c "SELECT pg_reload_conf();"
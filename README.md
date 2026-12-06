# finance-install

Installer for a private, self-hosted Finance app on an Ubuntu VM. This repository holds only the
installer: no application code and no secrets. The app image is private and needs a read-only token.

```sh
curl -fsSL https://raw.githubusercontent.com/metine44/finance-install/main/install.sh | sudo bash
```

Updates afterwards, on the VM: `sudo finance update`

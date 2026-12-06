# finance-install

Installers for a self-hosted home server on an Ubuntu VM. This repository holds only installer
scripts: no application code and no secrets.

**Finance** (private app, its image needs a read-only token). Updates: `sudo finance update`

```sh
curl -fsSL https://raw.githubusercontent.com/metine44/finance-install/main/install.sh | sudo bash
```

**Paperless-ngx**, the document archive, on the same VM. Updates: `sudo paperless update`

```sh
curl -fsSL https://raw.githubusercontent.com/metine44/finance-install/main/paperless.sh | sudo bash
```

**Encrypted backup to Google Drive** of both, with rclone. Connect with a tunnel for the Google sign-in:

```sh
ssh -L 53682:127.0.0.1:53682 USER@VM
curl -fsSL https://raw.githubusercontent.com/metine44/finance-install/main/cloud-backup.sh | sudo bash -s setup
```

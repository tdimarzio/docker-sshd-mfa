# docker-sshd-mfa

A single-container SSH jump host with **password + Google Authenticator (TOTP)** login, modern-crypto-only `sshd` settings, persistent config on a host volume, and an optional Synology DSM helper that emails you about login activity.

Built for a home lab / NAS: run it on a Synology (Container Manager or Portainer) or any Docker host, then use it to reach services on your LAN with SSH port forwarding (`-L`) or a SOCKS proxy (`-D`).

> **Status:** hobby/homelab project, provided as-is. Read [Security notes and known limitations](#security-notes-and-known-limitations) before exposing it to anything beyond a trusted network.

---

## Features

- Ubuntu container running OpenSSH on port **2222**
- **Two factors required:** Linux password and a TOTP code (`pam_google_authenticator`)
- Public-key auth disabled by design; `keyboard-interactive` only
- Modern crypto only: `curve25519-sha256` key exchange, `chacha20-poly1305` / `aes256-gcm` ciphers, `hmac-sha2-*-etm` MACs
- Root login disabled, `AllowUsers` locked to the single user you create, `MaxAuthTries 3`, connection rate limiting
- TCP **local** forwarding and dynamic (SOCKS) forwarding allowed; agent, X11 and tunnel forwarding disabled
- Verbose auth logging to `config/logs/auth.log` (world-readable on the host so you can expose it read-only over SMB)
- Interactive first-run wizard (`setup-config`): creates the user, sets the password, shows the TOTP QR code
- Everything that matters persists in `./config` (host keys, user, TOTP secret, logs)
- Optional: `synology/watch-auth.sh` emails you on logins, bad TOTP codes, failed passwords and invalid usernames

## Repository contents

| File | Purpose |
|---|---|
| `docker-compose.yml` | Compose definition for the container |
| `boot.sh` | Container entrypoint and the `setup-config` wizard (bind-mounted read-only) |
| `synology/watch-auth.sh` | Optional DSM Task Scheduler script that emails auth events |
| `LICENSE` | MIT |

## How it works

1. `boot.sh` is the container entrypoint. If `config/config.env` does not exist yet, the container just idles and waits for you to run `setup-config`.
2. `setup-config` asks for a username, installs/configures everything, creates the user (home directory lives in `config/home_<user>`), sets the password, runs `google-authenticator` (QR code and emergency scratch codes), then starts `sshd`.
3. On every later start, `boot.sh` re-provisions packages and the hardened `sshd_config`, restores the saved account files from `config/auth/`, and runs `sshd` in the foreground.

Because provisioning uses `apt` on **every start**, the container needs internet access and takes roughly a minute before port 2222 starts answering.

## Requirements

- Docker Engine with Compose, or Synology DSM 7.2+ with **Container Manager**, or Portainer
- Outbound internet from the container (apt)
- An authenticator app (Google Authenticator, Aegis, Authy, 1Password, ...)
- **Accurate time on the host.** TOTP codes depend on the clock; enable NTP on your NAS/host.
- `boot.sh` must keep **LF (Unix) line endings**. If you edit it on Windows, make sure your editor saves LF, not CRLF.

---

## Quick start (any Docker host)

```bash
mkdir -p ~/sshd && cd ~/sshd
# place docker-compose.yml and boot.sh in this folder, then:
docker compose up -d
docker exec -it docker_sshd setup-config
```

Follow [First-time setup](#first-time-setup-setup-config).

---

## Synology DSM setup

Pick **one** of the two methods. In both, the host folder used below is `/volume1/docker/sshd` (File Station path `/docker/sshd`). Change it if you prefer another location.

### Common prep (both methods)

1. In **File Station**, create the folder `docker/sshd` (the `docker` shared folder normally already exists).
2. Upload **`docker-compose.yml`** and **`boot.sh`** into it.
3. *Optional but recommended:* create an empty `config` folder inside it.
4. In **Control Panel > Security > Firewall**, allow TCP **2222** from your LAN only. (DSM itself uses port 22, which is why this container uses 2222.)

> **Important:** `boot.sh` must exist at `/volume1/docker/sshd/boot.sh` *before* you start the container. If it does not, Docker creates an empty **directory** with that name and the container will fail to start. If that happens, stop the container, delete the `boot.sh` directory, upload the real file and start again.

### Method A: Container Manager (DSM 7.2+)

1. Open **Container Manager > Project > Create**.
2. Project name: `sshd`. Path: `/docker/sshd`. For the compose source, use the wizard's file browser to select the compose file you uploaded (any file name works).
3. Click through the remaining pages (skip Web Station) and finish. The project builds and starts the container. Container Manager writes its own `compose.yaml` into the project folder; if you change settings later, edit that generated file (or the project in Container Manager) rather than your original upload.
4. Open **Container > docker_sshd > Details > Terminal**, create a new terminal session running `bash`, and run:

   ```bash
   setup-config
   ```

   If the QR code looks garbled in the DSM terminal, enlarge the window. As a fallback, `google-authenticator` also prints the secret key as text, which you can type into your authenticator app manually.

5. Continue with [First-time setup](#first-time-setup-setup-config).

### Method B: Portainer

Stacks created in Portainer's web editor do not resolve relative paths like `./config` the way Compose on the command line does, so use **absolute host paths**. Create a stack with this content instead of the repo's `docker-compose.yml`:

```yaml
services:
  docker_sshd:
    image: ubuntu:latest
    container_name: docker_sshd
    hostname: docker-sshd
    network_mode: bridge
    init: true
    restart: unless-stopped
    stdin_open: true
    tty: true
    ports:
      - "2222:2222"
    volumes:
      - /volume1/docker/sshd/config:/data
      - /volume1/docker/sshd/boot.sh:/boot.sh:ro
    environment:
      - DEBIAN_FRONTEND=noninteractive
    entrypoint: ["/bin/bash", "/boot.sh"]
```

1. **Stacks > Add stack**, name it `sshd`, paste the YAML above into the **Web editor**, and **Deploy the stack**.
2. Go to **Containers > docker_sshd > Console**, choose command `/bin/bash`, click **Connect**, and run:

   ```bash
   setup-config
   ```

3. Continue with [First-time setup](#first-time-setup-setup-config).

---

## First-time setup (`setup-config`)

Run `setup-config` inside the container (see the method you chose above). The wizard:

1. Asks for an SSH username (lowercase letters, digits, `_` or `-`; not `root`).
2. Installs packages and writes the hardened configuration.
3. Prompts you to set the user's **password** (twice).
4. Displays a **QR code**. Scan it with your authenticator app and **save the emergency scratch codes** somewhere safe. Each scratch code works once in place of a TOTP code.
5. Waits for you to press Enter, then starts `sshd`.

When it prints "Setup complete", test it from another machine:

```bash
ssh -p 2222 <user>@<nas-ip>
# Password:  (your Linux password)
# Verification code:  (6-digit TOTP)
```

## Using it as a jump host

Local port forward (reach a LAN web UI at http://localhost:8080):

```bash
ssh -p 2222 -N -L 8080:192.168.1.20:80 <user>@<nas-ip>
```

SOCKS proxy (point your browser/app at `localhost:1080`):

```bash
ssh -p 2222 -N -D 1080 <user>@<nas-ip>
```

Remote (`-R`) forwarding, agent forwarding, X11 and tunnel devices are disabled.

---

## Optional: Synology login alerts (`synology/watch-auth.sh`)

`watch-auth.sh` watches `config/logs/auth.log` and exits non-zero (printing the matching lines) when something interesting happens, so DSM's Task Scheduler emails you the output. It alerts on:

- successful logins (`Accepted keyboard-interactive`)
- wrong TOTP code after a correct password (`Invalid verification code`)
- invalid usernames (`Invalid user`)
- failed password for the configured user

It reads only the *new* part of the log each run (offset stored in `/var/tmp/sshd_alert.offset`), caps output at 20 lines, and parses the username from `config.env` as data rather than sourcing it, because the file lives on a container-writable volume and the script runs as root on the host.

**Setup**

1. Upload `watch-auth.sh` to the NAS, e.g. `/volume1/docker/sshd/watch-auth.sh`, and edit `BASE_DIR` at the top if your path differs.
2. Configure outgoing email in **Control Panel > Notification > Email** and send a test message.
3. **Control Panel > Task Scheduler > Create > Scheduled Task > User-defined script**
   - **General:** task name `sshd auth alert`, user **root**
   - **Schedule:** run daily, repeat **every 1 minute**, first run `00:00`, last run `23:59`
   - **Task Settings:** run command `bash /volume1/docker/sshd/watch-auth.sh`; enable **Send run details by email** and **Send run details only when the script terminates abnormally**; enter your email address
4. Log in once and confirm you get an email within a minute or two.

Notes:

- The first run only records a baseline; it does not alert on old log lines.
- If the log is truncated or rotated the script resets itself.
- If the log file disappears the script exits quietly (no alert), so occasionally confirm `auth.log` still exists.
- If you expose the port to the internet, `Invalid user` alerts from scanners will be frequent. Better: do not expose it (use a VPN).
- Optional tweak: attempts by existing but non-allowed accounts (for example `root`) are logged as "not allowed because not listed in AllowUsers". Add `|not allowed because` to `PATTERN` if you want those too.

---

## Operations

**View logs.** Container logs via Container Manager/Portainer, or read `config/logs/auth.log` on the host (readable over SMB if you share the folder read-only).

**Update the image/packages.** Restart the container; it runs `apt-get update && upgrade` on every start. To pull a newer Ubuntu base image, recreate the project/stack.

**Change the password.** The password hash is restored from `config/auth/shadow` at boot, so a plain `passwd` inside the container will be undone on the next restart. Do both:

```bash
passwd <user>
cp -p /etc/shadow /data/auth/shadow
```

**Back up.** Back up the whole `config/` folder (for example with Hyper Backup). It contains your host keys, password hash and TOTP secret, so treat it as sensitive and never publish it.

**Full reset.** Stop and remove the container/project, delete the contents of `config/` (keep `config/host_keys/` if you want clients to keep trusting the same host key), start it again and re-run `setup-config`.

**Lost your authenticator.** Log in with a scratch code. If you have none left, reset as above or edit the user's `config/home_<user>/.google_authenticator` from the host.

## Security notes and known limitations

- **Not for direct internet exposure as-is.** Two factors, rate limiting and modern crypto help, but there is no fail2ban or key-based auth. If you need remote access, put it behind a VPN, or change `AuthenticationMethods` to `publickey,keyboard-interactive` and add intrusion banning.
- **It is a pivot into your LAN.** Local and SOCKS forwarding are allowed to any reachable host and port. Anyone who passes MFA can reach your internal services. Add `PermitOpen` rules to `sshd_config` if you want to restrict destinations.
- **The user has a normal shell** inside the container (no `ForceCommand`), and `MaxSessions` is 2.
- **No container-level hardening** (capability dropping, read-only filesystem, `no-new-privileges`). The container runs sshd as root, as sshd requires.
- **Not reproducible builds.** The image is `ubuntu:latest` and packages are installed and upgraded on every start, so a start without internet fails and package versions drift. Pin the image tag if you care.
- **Account files are restored from a snapshot** (`passwd`, `shadow`, `group`, `gshadow`) saved at setup time. Large changes to the base image's system accounts could conflict with that snapshot.
- **`auth.log` is never rotated.** The container has no logrotate. Truncate it occasionally (for example monthly with a DSM scheduled task running `: > /volume1/docker/sshd/config/logs/auth.log`); `watch-auth.sh` handles truncation.
- **`auth.log` is world-readable (0644)** so it can be shared over SMB. It contains usernames and source IPs of login attempts.
- **TOTP is time-based and strict** (`-W` disallows the extra tolerance window, `-d` disallows code reuse). Clock drift on the host will cause "Invalid verification code".

## Troubleshooting

| Symptom | Likely cause / fix |
|---|---|
| Container exits immediately or restarts | `boot.sh` missing at the mounted path (Docker made a directory), or saved with CRLF line endings. Fix the file and restart. |
| Connection refused on 2222 right after start | Normal for about a minute while apt runs. Watch the container log for sshd starting. |
| "Container ready. Open Portainer Console (bash) and run: setup-config" in the log | Setup has not been completed yet. Run `setup-config`. |
| `setup-config: command not found` | Open a `bash` session in the container. The command is installed at boot. |
| Password accepted but "Verification code" keeps failing | Check host time/NTP; make sure you are using the newest 6-digit code; try a scratch code. |
| Permission denied immediately | Username is not the one created in setup (`AllowUsers` is locked to it). |
| Alert emails never arrive | Test DSM email notification first; run the script by hand as root and check its output and exit code. |

## License

MIT. See [LICENSE](LICENSE).

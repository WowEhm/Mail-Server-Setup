# Mail-Server-Setup
This repository contains a Bash script, that fully automates the setup and testing of a simple mail server lab environment.


# Lab 7 – Automated Postfix Mail Server + DNS + Firewall

This repository contains a Bash script, `lab7.sh`, that fully automates the setup and testing of a simple mail server lab environment.

The script configures:

- Postfix as an SMTP server on `mail.example47.lab`
- DNS forward zone with MX and A records
- Firewall rules (iptables) to restrict SMTP access
- Local UNIX users and Maildir delivery
- `/etc/aliases` and a `geeks` mail alias
- Client-side `mailx` configuration over SSH
- Automatic test emails to verify routing and masquerading

> **Goal:** Meet all requirements of the lab rubric using a single automated script.

---

## Lab Topology & Assumptions

- **Domain:** `example47.lab`
- **Server (SRV / ns1 / mail):**
  - Hostname: `cart0250-SRV.example47.lab`
  - FQDN: `mail.example47.lab`
  - IP: `172.16.30.47`
- **Client (CLT):**
  - Hostname: `cart0250-CLT.example47.lab`
  - IP: `172.16.31.x`
  - SSH target used in the script: `root@cart0250-CLT`

Networks (as used in the script):

- **Client network:** `172.16.31.0/28`
- **Server network:** `172.16.30.0/28`
- **Alias network:** `172.16.32.0/28` (explicitly *rejected* from SMTP)

Adjust these variables at the top of `lab7.sh` if your MN or addressing differs.

---

## What the Script Does (Server-Side)

On the **server (SRV)**, `lab7.sh` performs:

1. **Safety checks**
   - Ensures the script is run as `root`.
   - Backs up critical config files before modifying them.

2. **Firewall configuration (iptables)**
   - Flushes existing rules.
   - Allows:
     - Established/related traffic
     - Loopback
     - SSH (tcp/22)
     - DNS (tcp/53, udp/53) from the client network
     - SMTP (tcp/25) from client and server networks
   - Explicitly **REJECTs SMTP from the alias network**.
   - Drops all other inbound traffic.
   - Restarts `iptables` and prints current rules.

3. **SELinux configuration**
   - Edits `/etc/sysconfig/selinux` and `/etc/selinux/config`:
     - Sets `SELINUX=disabled`
   - Notes that a reboot is required for SELinux changes to fully apply.

4. **Postfix installation and configuration**
   - Installs `postfix` via `dnf` (if not already installed).
   - Backs up `/etc/postfix/main.cf`.
   - Uses `postconf` to set:
     - `myhostname = mail.example47.lab`
     - `mydomain = example47.lab`
     - `myorigin = $mydomain`
     - `inet_interfaces = localhost, 172.16.30.47`
     - `inet_protocols = all`
     - `mydestination = $myhostname, localhost.$mydomain, localhost, $mydomain`
     - `mynetworks = <client_net>, 127.0.0.0/8`
     - `masquerade_domains = example47.lab`
     - `home_mailbox = Maildir/`
     - `alias_maps` and `alias_database` = `hash:/etc/aliases`
   - Enables and restarts `postfix`.

5. **User management**
   - Ensures local UNIX users exist:
     - `abc`
     - `cst8246`
   - Creates them if missing (with basic passwords).

6. **DNS zone and MX record**
   - Works with `/var/named/fwd.example47.lab`.
   - If the zone file does not exist, creates it with:
     - SOA for `ns1.example47.lab`
     - `NS` records for `ns1` and `ns2`
     - `MX 10 mail.example47.lab`
     - `A` records for `ns1`, `ns2`, `www`, `secure`, `mail`
   - If the zone file exists, ensures:
     - `@ IN MX 10 mail.example47.lab`
     - `mail IN A 172.16.30.47`
   - Restarts `named`.

7. **Resolver configuration**
   - Backs up `/etc/resolv.conf`.
   - Sets:
     ```text
     search example47.lab
     nameserver 172.16.30.47
     ```

8. **Aliases configuration**
   - Backs up `/etc/aliases`.
   - Ensures:
     ```text
     dnsadm:  root
     geeks:   cst8246, dnsadm, abc@mail.example47.lab., cst8246@mail.example47.lab
     ```
   - Rebuilds alias database: `postalias /etc/aliases`.
   - Verifies expansion: `postalias -q geeks /etc/aliases`.

---

## What the Script Does (Client-Side)

Using a single SSH session to `root@cart0250-CLT`, the script:

1. Installs `mailx` (if not already installed):
   ```bash
   rpm -q mailx >/dev/null 2>&1 || yum install -y mailx

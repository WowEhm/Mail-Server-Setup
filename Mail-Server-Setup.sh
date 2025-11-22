#!/bin/bash
# setup_mail_server.sh
# Automate Postfix + DNS MX + basic firewall + aliases + client mailx config
# By Jacob Carter | WowEhm
# Domain: example47.lab

set -e

############################################
# VARIABLES – CHANGE IF YOUR IP / HOSTS DIFFER
############################################
MN="47"

SERVER_IP="172.16.30.${MN}"
ALIAS_IP="172.16.32.${MN}"           
CLIENT_NET="172.16.31.0/28"          
LOOPBACK_NET="127.0.0.0/8"
SERVER_NET="172.16.30.0/28"
ALIAS_NET="172.16.32.0/28"


DOMAIN="example${MN}.lab"
MAIL_HOSTNAME="mail.${DOMAIN}"
NS1_HOSTNAME="ns1.${DOMAIN}"
NS2_HOSTNAME="ns2.${DOMAIN}"

ZONE_FILE="/var/named/fwd.${DOMAIN}"

# SELinux config paths
SELINUX_CFG1="/etc/sysconfig/selinux"
SELINUX_CFG2="/etc/selinux/config"

# --- NEW: client SSH target (adjust for your lab) ---
# Use root (recommended for non-interactive yum + editing /etc/mail.rc)
CLIENT_SSH_TARGET="root@cart0250-CLT"
##############################

#############################
# 1. SAFETY + PRECHECKS
#############################
if [[ $EUID -ne 0 ]]; then
    echo "[-] This script must be run as root."
    exit 1
fi

echo "[*] Starting mail server automation for ${MAIL_HOSTNAME} (${SERVER_IP})"

############################################
# 2. FLUSH iptables + BASIC RULES
############################################
echo "[*] Flush existing firewall rules"
iptables -F

echo "[*] Adding simple iptables rules (SSH + DNS + SMTP from client net)..."

# Allow SSH
iptables -A INPUT -p tcp --dport 22 -j ACCEPT

# Allow DNS from client net
iptables -A INPUT -p udp -s "${CLIENT_NET}" --dport 53 -j ACCEPT
iptables -A INPUT -p tcp -s "${CLIENT_NET}" --dport 53 -j ACCEPT

# Allow SMTP from client net
iptables -A INPUT -p tcp -s "${CLIENT_NET}" --dport 25 -j ACCEPT
# Allow SMTP from server network
iptables -A INPUT -p tcp -s "${SERVER_NET}"  --dport 25 -j ACCEPT

# Explicitly REJECT SMTP from alias network
iptables -A INPUT -p tcp -s "${ALIAS_NET}"   --dport 25 -j REJECT


systemctl restart iptables

echo "[+] iptables rules applied."

######################
# 3. DISABLE SELINUX 
######################
disable_selinux_file() {
    local f="$1"
    if [[ -f "$f" ]]; then
        echo "[*]  Disabling SELinux in $f ..."
        cp -p "$f" "${f}.bak.$(date +%F-%H%M%S)"
        sed -ri 's/^SELINUX=.*/SELINUX=disabled/' "$f"
    fi
}

disable_selinux_file "$SELINUX_CFG1"
disable_selinux_file "$SELINUX_CFG2"

echo "[!] SELinux set to disabled. Reboot required for it to fully take effect."

############################################
# 4. INSTALL POSTFIX IF NEEDED
############################################
if rpm -q postfix >/dev/null 2>&1; then
    echo "[*] postfix already installed, skipping dnf install."
else
    echo "[*] Installing postfix..."
    dnf install -y postfix
fi

############################################
# 5. BACKUP main.cf
############################################
POSTFIX_MAIN="/etc/postfix/main.cf"
if [[ -f "$POSTFIX_MAIN" ]]; then
    cp -p "$POSTFIX_MAIN" "${POSTFIX_MAIN}.bak.$(date +%F-%H%M%S)"
    echo "[+] Backed up ${POSTFIX_MAIN}."
fi

############################################
# 6. APPLY YOUR main.cf SETTINGS VIA postconf
############################################
echo "[*] Configuring postfix main.cf via postconf..."

postconf -e "myhostname = ${MAIL_HOSTNAME}"
postconf -e "mydomain = ${DOMAIN}"
postconf -e "myorigin = \$mydomain"

# Listen on localhost + server IP (for user@[IP] tests)
postconf -e "inet_interfaces = localhost, ${SERVER_IP}"
postconf -e "inet_protocols = all"

# Final destinations
postconf -e "mydestination = \$myhostname, localhost.\$mydomain, localhost, \$mydomain"

# Trusted networks (your subnetwork + loopback)
postconf -e "mynetworks = ${CLIENT_NET}, ${LOOPBACK_NET}"

# Masquerade the domain (so mail appears from user@example47.lab)
postconf -e "masquerade_domains = ${DOMAIN}"

# Deliver to ~/Maildir/
postconf -e "home_mailbox = Maildir/"

# Aliases DB settings
postconf -e "alias_maps = hash:/etc/aliases"
postconf -e "alias_database = hash:/etc/aliases"

echo "[+] Postfix main.cf updated."

############################################
# 7. ENABLE + RESTART POSTFIX
############################################
echo "[*] Enabling and restarting postfix..."
systemctl enable postfix
systemctl restart postfix
systemctl --no-pager status postfix | head -n 5 || true

############################################
# 8. CREATE TEST USERS (abc, cst8246)
############################################
create_user_if_missing() {
    local u="$1"
    if id "$u" &>/dev/null; then
        echo "[*] User $u already exists, skipping."
    else
        echo "[*] Creating user $u ..."
        useradd "$u"
        echo "${u}" | passwd --stdin "$u" >/dev/null 2>&1 || echo "[!] Set a password for $u manually."
    fi
}

create_user_if_missing "abc"
create_user_if_missing "cst8246"

############################################
# 9. CONFIGURE DNS ZONE WITH MX + mail A
############################################
echo "[*] Configuring DNS zone: ${ZONE_FILE}"

if [[ ! -f "$ZONE_FILE" ]]; then
    echo "[!] Zone file ${ZONE_FILE} not found. Creating a fresh one."
    cat > "$ZONE_FILE" <<EOF
\$TTL 86400
@       IN      SOA     ${NS1_HOSTNAME}. dnsadm.${DOMAIN}. (
                        2025110601 ; Serial
                        1D         ; Refresh
                        1H         ; Retry
                        1W         ; Expire
                        3H )       ; Minimum
@       IN      NS      ${NS1_HOSTNAME}.
@       IN      NS      ${NS2_HOSTNAME}.
@       IN      MX 10   ${MAIL_HOSTNAME}.
ns1     IN      A       ${SERVER_IP}
ns2     IN      A       172.16.31.${MN}
ftp     IN      A       ${ALIAS_IP}
www     IN      A       ${SERVER_IP}
secure  IN      A       ${ALIAS_IP}
mail    IN      A       ${SERVER_IP}
EOF
else
    echo "[*] Zone file exists, ensuring MX and mail A records are present..."

    if ! grep -qE "IN[[:space:]]+MX[[:space:]]+10[[:space:]]+${MAIL_HOSTNAME}\.?$" "$ZONE_FILE"; then
        echo "[+] Adding MX 10 ${MAIL_HOSTNAME} to ${ZONE_FILE}"
        echo "@       IN      MX 10   ${MAIL_HOSTNAME}" >> "$ZONE_FILE"
    fi

    if ! grep -qE "^mail[[:space:]]+IN[[:space:]]+A[[:space:]]+${SERVER_IP}$" "$ZONE_FILE"; then
        echo "[+] Adding mail A ${SERVER_IP} to ${ZONE_FILE}"
        echo "mail    IN      A       ${SERVER_IP}" >> "$ZONE_FILE"
    fi
fi

echo "[*] Restarting named..."
systemctl restart named
systemctl --no-pager status named | head -n 5 || true

############################################
# 10. SET /etc/resolv.conf TO USE THIS SERVER
############################################
echo "[*] Updating /etc/resolv.conf to use ${SERVER_IP}..."
if [[ -f /etc/resolv.conf ]]; then
    cp -p /etc/resolv.conf /etc/resolv.conf.bak.$(date +%F-%H%M%S)
fi

cat > /etc/resolv.conf <<EOF
search ${DOMAIN}
nameserver ${SERVER_IP}
EOF

echo "[+] /etc/resolv.conf updated."

############################################
# 11. SETUP ALIASES (dnsadmin + geeks)
############################################
echo "[*] Configuring /etc/aliases..."

ALIASES_FILE="/etc/aliases"
cp -p "$ALIASES_FILE" "${ALIASES_FILE}.bak.$(date +%F-%H%M%S)"

# dnsadmin -> root
if ! grep -q '^dnsadmin:' "$ALIASES_FILE" 2>/dev/null; then
    echo "dnsadm:    root" >> "$ALIASES_FILE"
fi

# geeks example from your lab
if ! grep -q '^geeks:' "$ALIASES_FILE" 2>/dev/null; then
    echo "geeks:       cst8246, dnsadm, abc@${MAIL_HOSTNAME}., cst8246@${MAIL_HOSTNAME}" >> "$ALIASES_FILE"
fi

echo "[*] Rebuilding alias database..."
postalias /etc/aliases

echo "[*] Verifying geeks alias expansion:"
postalias -q geeks /etc/aliases || true


############################################
# 12. CONFIGURE CLIENT mailx VIA SINGLE SSH
############################################
echo "----------------------------------------------------------"
echo "[*] Configuring client mailx on ${CLIENT_SSH_TARGET}"
echo "    (you may be asked for the client root password once)"
echo "----------------------------------------------------------"

ssh "${CLIENT_SSH_TARGET}" <<REMOTE
set -e

echo "[CLIENT] Checking/installing mailx..."
rpm -q mailx >/dev/null 2>&1 || yum install -y mailx

echo "[CLIENT] Backing up /etc/mail.rc if it exists..."
if [ -f /etc/mail.rc ]; then
    cp -p /etc/mail.rc /etc/mail.rc.bak.\$(date +%F-%H%M%S)
fi

echo "[CLIENT] Writing new /etc/mail.rc..."
cat > /etc/mail.rc <<EOF
# This is the configuration file for Heirloom mailx (formerly
# known under the name "nail".
# See mailx(1) for further options.
# This file is not overwritten when 'make install' is run in
# the mailx build process again.

# Sccsid @(#)nail.rc    2.11 (gritter) 8/2/08

# Do not forward to mbox by default since this is likely to be
# irritating for most users today.
set hold

# Append rather than prepend when writing to mbox automatically.
# This has no effect unless 'hold' is unset again.
set append

# Ask for a message subject.
set ask

# Assume a CRT-like terminal and invoke a pager.
set crt

# Messages may be terminated by a dot.
set dot

# Do not remove empty mail folders in the spool directory.
# This may be relevant for privacy since other users could
# otherwise create them with different permissions.
set keep

# Do not remove empty private mail folders.
set emptybox

# Quote the original message in replies by "> " as usual on the Internet.
set indentprefix="> "

# Automatically quote the text of the message that is responded to.
set quote

# Outgoing messages are sent in ISO-8859-1 if all their characters are
# representable in it, otherwise in UTF-8.
set sendcharsets=iso-8859-1,utf-8

# Display sender's real names in header summaries.
set showname

# Display the recipients of messages sent by the user himself in
# header summaries.
set showto

# Automatically check for new messages at each prompt, but avoid polling
# of IMAP servers or maildir folders.
set newmail=nopoll

# If threaded mode is activated, automatically collapse thread.
set autocollapse

# Mark messages that have been answered.
set markanswered

# Hide some header fields which are uninteresting for most human readers.
ignore received in-reply-to message-id references
ignore mime-version content-transfer-encoding

# Only include selected header fields when forwarding messages.
fwdretain subject date from to

# For Linux and BSD, this should be set.
#set bsdcompat
set smtp=smtp://${SERVER_IP}:25
EOF

echo "[CLIENT] Sending test messages ..."
echo "test1" | mail -v -s "test1"    geeks@[${SERVER_IP}]
echo "test2" | mail -v -s "test2"  cst8246@mail.${DOMAIN}
echo "test3" | mail -v -s "test3"  geeks@${DOMAIN}

echo "[CLIENT] Done. Check Maildir on the server."
REMOTE

############################################
# 13. FINAL INFO
############################################
echo "=========================================================="
echo "[+] Mail server automation complete."
echo "    Hostname     : ${MAIL_HOSTNAME}"
echo "    IP           : ${SERVER_IP}"
echo "    Domain       : ${DOMAIN}"
echo "    Trusted net  : ${CLIENT_NET}"
echo
echo
echo "Current iptables rules:"
iptables -L INPUT -n --line-numbers
echo "=========================================================="

dig mx example47.lab

dig mail.example47.lab

iptables -L -n --line-numbers

echo "########### cst8246 Mailbox ###########"

echo
echo
ls -l /home/cst8246/Maildir/new/

echo
echo
echo "*********** abc Mailbox ***************"

echo
echo
ls -l /home/abc/Maildir/new/

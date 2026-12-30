#!/bin/bash
# Runs ONE scenario (see tests/run.sh), as root inside its own container.
# "me" is the local user; srv@server1 and srv2@server2 are the remote accounts.
# shellcheck disable=SC2016,SC2088  # quoted snippets and paths are expanded elsewhere

SCRIPT=/ssh-setup.sh
LOG=/tmp/ssh-setup.log
ME=/home/me/.ssh
KEY=$ME/k                    # the key being rotated
ORIG=/root/k.orig            # pristine copy of it
failures=0

# check "description" command...
check() {
    local desc="$1"; shift
    if "$@"; then echo "ok    $desc"; else echo "FAIL  $desc"; failures=$((failures + 1)); fi
}
not() { ! "$@"; }

as() { local u="$1"; shift; runuser -u "$u" -- env HOME="/home/$u" "$@"; }

start_sshd() {
    local opts=(-o PasswordAuthentication=no -o MaxStartups=100 -o MaxAuthTries=20 "$@")
    # PerSourcePenalties (OpenSSH 9.8+) would throttle us; older versions reject it.
    /usr/sbin/sshd "${opts[@]}" -o PerSourcePenalties=no 2>/dev/null || /usr/sbin/sshd "${opts[@]}"
}

new_key() { as me ssh-keygen -q -t "${2:-ed25519}" -N '' -C "${3:-$1 (created 2026-01-01)}" -f "$ME/$1"; }

# Replace account $1's authorized_keys with stdin
authorize() {
    cat > "/home/$1/.ssh/authorized_keys"
    chown "$1:" "/home/$1/.ssh/authorized_keys"; chmod 600 "/home/$1/.ssh/authorized_keys"
}

write_config() { cat > "$ME/config"; chown me: "$ME/config"; chmod 600 "$ME/config"; }

rotate() { as me bash "$SCRIPT" --rotate --alias "$1" </dev/null >"$LOG" 2>&1; rc=$?; }

succeeded() { [[ $rc == 0 ]]; }
refused() { [[ $rc != 0 ]]; }
old_key_kept() { cmp -s "$KEY" "$ORIG" && cmp -s "$KEY.pub" "$ORIG.pub"; }
old_key_authorized() { grep -qF "$(cut -d' ' -f2 "$ORIG.pub")" /home/srv/.ssh/authorized_keys; }
no_leftovers() { [[ -z "$(find "$ME" -name '*rotate*')" ]]; }
logged() { grep -qF -- "$1" "$LOG"; }

# Does key file $1 by itself log in? Ignores the config and any agent.
key_works() {
    as me ssh -F /dev/null -n -i "$1" -o IdentitiesOnly=yes -o IdentityAgent=none \
        -o BatchMode=yes "${2:-srv}@server1" true 2>/dev/null
}

SERVER1='Host server1
    HostName server1
    User srv
    Port 22
    IdentityFile ~/.ssh/k
    IdentitiesOnly yes'

# --- rotation -----------------------------------------------------------------

test_rotate() {
    write_config <<< "$SERVER1"
    rotate server1
    check "succeeds" succeeded
    check "key replaced" not old_key_kept
    check "new key works" key_works "$KEY"
    check "old key removed from server" not old_key_authorized
    check "no leftover files" no_leftovers
}

test_rotate_no_trailing_newline() {
    printf %s "$(cat "$ORIG.pub")" | authorize srv
    write_config <<< "$SERVER1"
    rotate server1
    check "succeeds" succeeded
    check "new key works" key_works "$KEY"
    check "old key removed from server" not old_key_authorized
}

# The install reports success but the server never gets the key, so only the old
# key (which the config also offers) can log in.
test_rotate_install_lost() {
    local swallow='case \"$SSH_ORIGINAL_COMMAND\" in *cat*) cat >/dev/null;; *) eval \"$SSH_ORIGINAL_COMMAND\";; esac'
    printf 'command="%s" %s\n' "$swallow" "$(cat "$ORIG.pub")" | authorize srv
    write_config <<< "$SERVER1"
    rotate server1
    check "refused" refused
    check "old key kept" old_key_kept
    check "old key still works" key_works "$KEY"
    check "no leftover files" no_leftovers
}

# No old private key, so ssh-copy-id does the install; a "Host *" key logs in.
test_rotate_ssh_copy_id_fallback() {
    new_key star; authorize srv < "$ME/star.pub"; rm "$KEY"
    write_config <<< "$SERVER1

Host *
    IdentityFile ~/.ssh/star"
    rotate server1
    check "succeeds" succeeded
    check "new key itself works" key_works "$KEY"
}

test_rotate_old_key_in_agent() {
    write_config <<< "$SERVER1"
    as me ssh-agent bash -c "ssh-add -q ~/.ssh/k && bash $SCRIPT --rotate --alias server1" \
        </dev/null >"$LOG" 2>&1; rc=$?
    check "succeeds" succeeded
    check "new key works" key_works "$KEY"
}

# Settings from the config must still apply while the key is being verified.
test_rotate_through_proxyjump() {
    new_key j; authorize srv2 < "$ME/j.pub"
    write_config <<< "Host jump
    HostName server2
    User srv2
    IdentityFile ~/.ssh/j

$SERVER1
    ProxyJump jump"
    rotate server1
    check "succeeds" succeeded
    check "new key works" key_works "$KEY"
}

test_rotate_rsa_quiet_md5() {
    new_key r rsa; authorize srv < "$ME/r.pub"; cp "$ME/r" /root/r.orig
    write_config <<< "Host r
    HostName server1
    User srv
    IdentityFile ~/.ssh/r

Host *
    LogLevel QUIET
    FingerprintHash md5"
    rotate r
    check "succeeds" succeeded
    check "key replaced" not cmp -s "$ME/r" /root/r.orig
    check "new key works" key_works "$ME/r"
}

# The server drops the new key right after its first login, so it fails the
# second check, once it has been moved into place.
test_rotate_restores_old_key() {
    cat > /home/srv/drop.sh <<'X'
f=$HOME/.ssh/authorized_keys; grep -v rotated "$f" > "$f.n"; cat "$f.n" > "$f"; rm "$f.n"
X
    sed -i '1i if [ "$BASH_EXECUTION_STRING" = true ]; then sh ~/drop.sh; fi' /home/srv/.bashrc
    write_config <<< "$SERVER1"
    rotate server1
    check "fails" refused
    check "says so" logged "the old key is restored"
    check "old key restored" old_key_kept
    check "old key still works" key_works "$KEY"
    check "no leftover files" no_leftovers
}

# The server says yes to the new key, then rejects its signature; ssh moves on to
# another key, a PEM one without a .pub, which it uses without asking first.
test_rotate_signature_rejected() {
    as me ssh-keygen -q -t rsa -b 2048 -m PEM -N '' -f "$ME/star"
    install -d /etc/keys; cat "$ORIG.pub" "$ME/star.pub" > /etc/keys/srv; rm "$ME/star.pub"
    cat > /usr/local/bin/flaky-keys <<'X'
#!/bin/bash
grep -qF "$1" /etc/keys/srv && exit
echo x >> /tmp/lookups; (( $(wc -l < /tmp/lookups) % 2 )) && echo "ssh-ed25519 $1"
X
    chmod 755 /usr/local/bin/flaky-keys
    pkill -x sshd; sleep 0.3
    start_sshd -o AuthorizedKeysFile=/etc/keys/%u -o AuthorizedKeysCommandUser=root \
        -o "AuthorizedKeysCommand=/usr/local/bin/flaky-keys %k"
    write_config <<< "Host *
    IdentityFile ~/.ssh/star

$SERVER1"
    rotate server1
    check "server was asked about the new key" test -s /tmp/lookups
    check "refused" refused
    check "old key kept" old_key_kept
}

# Killed while the new key, already in place, is being checked again.
test_rotate_interrupted() {
    sed -i '1i if [ "$BASH_EXECUTION_STRING" = true ]; then [ -e ~/again ] \&\& { touch /tmp/pending; sleep 3; }; touch ~/again; fi' /home/srv/.bashrc
    write_config <<< "$SERVER1"
    as me bash "$SCRIPT" --rotate --alias server1 </dev/null >"$LOG" 2>&1 &
    local job=$!
    for _ in {1..100}; do [[ -e /tmp/pending ]] && break; sleep 0.1; done
    pkill -TERM -u me -f -- '^bash /ssh-setup.sh --rotate'
    wait "$job"; rc=$?
    check "fails" refused
    check "old key restored" old_key_kept
    check "old key still works" key_works "$KEY"
    check "no leftover files" no_leftovers
}

# Settings for the alias apply, not those of an entry for its HostName.
test_rotate_connects_by_alias() {
    write_config <<< "Host prod
    IdentityFile ~/.ssh/k
    RemoteCommand uptime
    RequestTTY force

Host prod*
    HostName server1
    User srv

Host server1
    ProxyCommand false"
    rotate prod
    check "succeeds" succeeded
    check "new key works" key_works "$KEY"
}

# "me" may replace the private key but not the root-owned .pub beside it.
test_rotate_pub_not_replaceable() {
    install -d -m1777 /keys; cp "$ORIG" "$ORIG.pub" /keys/; mv /keys/k.orig /keys/k; mv /keys/k.orig.pub /keys/k.pub
    chown me: /keys/k; chmod 644 /keys/k.pub
    write_config <<< "${SERVER1/\~\/.ssh/\/keys}"
    rotate server1
    check "fails" refused
    check "says so" logged "the old key is restored"
    check "old key still in place" cmp /keys/k "$ORIG"
    check "no leftover files" test "$(ls /keys)" = $'k\nk.pub'
}

# User comes from "Host *", and the old key also opens the same-named account.
test_rotate_inherited_user() {
    install -d -m700 -o me -g me "$ME"; authorize me < "$ORIG.pub"
    write_config <<< "Host prod
    HostName server1
    IdentityFile ~/.ssh/k

Host *
    User srv"
    rotate prod
    check "succeeds" succeeded
    check "new key works for the alias's account" key_works "$KEY"
    check "same-named account untouched" cmp "$ME/authorized_keys" "$ORIG.pub"
}

# The install command has to survive whatever the remote login shell is.
rotate_with_login_shell() {
    printf %s "$(cat "$ORIG.pub")" | authorize srv
    usermod -s "$(command -v "$1")" srv
    write_config <<< "$SERVER1"
    rotate server1
    check "succeeds" succeeded
    check "new key works" key_works "$KEY"
    check "old key removed from server" not old_key_authorized
    check "says so" logged "Old key removed from the server"
}
test_rotate_login_shell_tcsh() { rotate_with_login_shell tcsh; }
test_rotate_login_shell_fish() { rotate_with_login_shell fish; }

test_check_age_rotates_batch() {
    new_key k2; authorize srv2 < "$ME/k2.pub"
    write_config <<< "$SERVER1

Host server2
    User srv2
    IdentityFile ~/.ssh/k2"
    printf yy | as me bash "$SCRIPT" --check-age >"$LOG" 2>&1
    check "first key replaced" not old_key_kept
    check "first key works" key_works "$KEY"
    check "second key replaced" grep -q '(rotated' "$ME/k2.pub"
    check "second key works" key_works "$ME/k2" srv2
}

# The first rotation fails (the server discards the new key); the second must still
# run, and the exit code must report the failure.
test_check_age_reports_failure() {
    printf 'command="cat >/dev/null" %s\n' "$(cat "$ORIG.pub")" | authorize srv
    new_key k2; authorize srv2 < "$ME/k2.pub"
    write_config <<< "$SERVER1

Host server2
    User srv2
    IdentityFile ~/.ssh/k2"
    printf yy | as me bash "$SCRIPT" --check-age >"$LOG" 2>&1; rc=$?
    check "exits non-zero" refused
    check "names the failed key" logged "Rotation of 'server1' failed"
    check "first key kept" old_key_kept
    check "second key replaced" grep -q '(rotated' "$ME/k2.pub"
    check "second key works" key_works "$ME/k2" srv2
}

# --- removing a key -------------------------------------------------------------

KEYS=/home/srv/.ssh/authorized_keys
# Authorize the main key plus "extra", with any text on stdin above them
authorize_extra() { new_key extra; cat - "$ORIG.pub" "$ME/extra.pub" | authorize srv; cp "$KEYS" /root/before; }
remove_key() { as me bash "$SCRIPT" --remove-key --alias server1 --pubkey "$1" </dev/null >"$LOG" 2>&1; rc=$?; }
keys_unchanged() { cmp "$KEYS" /root/before; }

remove_key_with_login_shell() {
    authorize_extra </dev/null
    usermod -s "$(command -v "$1")" srv
    write_config <<< "$SERVER1"
    remove_key "$ME/extra.pub"
    check "succeeds" succeeded
    check "only that key removed" cmp "$KEYS" "$ORIG.pub"
    check "mode 600" test "$(stat -c %a "$KEYS")" = 600
    remove_key "$KEY.pub"
    check "refuses to remove the last key" refused
    check "says why" logged "ONLY authorized key"
    check "last key still works" key_works "$KEY"
}
test_remove_key_bash() { remove_key_with_login_shell bash; }
test_remove_key_tcsh() { remove_key_with_login_shell tcsh; }
test_remove_key_fish() { remove_key_with_login_shell fish; }

# Comments and blank lines left behind don't count as another key.
test_remove_key_last_beside_comment() {
    printf '# managed keys\n\n%s\n' "$(cat "$ORIG.pub")" | authorize srv
    write_config <<< "$SERVER1"
    remove_key "$KEY.pub"
    check "refused" refused
    check "says why" logged "ONLY authorized key"
    check "key still works" key_works "$KEY"
}

# With bash as sh (Arch, Fedora), a failed redirect looks like "no lines left".
test_remove_key_read_only_dir() {
    ln -sf bash /bin/sh
    authorize_extra </dev/null; chmod 500 /home/srv/.ssh
    write_config <<< "$SERVER1"
    remove_key "$ME/extra.pub"
    check "fails" refused
    check "says why" logged "Could not update authorized_keys"
    check "file unchanged" keys_unchanged
}

# BusyBox grep exits 0 even when the disk fills up halfway through its output.
test_remove_key_disk_full() {
    local grep; grep=$(command -v grep)
    cat > /usr/local/bin/grep <<X
#!/bin/sh
case "\$1" in -v*) $grep "\$@" | head -c 40 ;; *) exec $grep "\$@" ;; esac
X
    chmod 755 /usr/local/bin/grep
    authorize_extra </dev/null
    write_config <<< "$SERVER1"
    remove_key "$ME/extra.pub"
    check "fails" refused
    check "says why" logged "Could not update authorized_keys"
    check "file unchanged" keys_unchanged
}

test_remove_key_unreadable_file() {
    authorize_extra </dev/null
    as srv cp "$KEYS" "${KEYS}2"; chmod 000 "$KEYS"      # logs in through authorized_keys2
    write_config <<< "$SERVER1"
    remove_key "$ME/extra.pub"
    check "fails" refused
    check "says why" logged "Could not update authorized_keys"
}

test_remove_key_forced_tty() {
    authorize_extra </dev/null
    write_config <<< "$SERVER1
    RequestTTY force"
    remove_key "$ME/extra.pub"
    check "succeeds" succeeded
    check "only that key removed" cmp "$KEYS" "$ORIG.pub"
}

# The old key is somewhere the cleanup doesn't look, so it still works.
test_rotate_old_key_elsewhere() {
    mv "$KEYS" "${KEYS}2"
    write_config <<< "$SERVER1"
    rotate server1
    check "succeeds" succeeded
    check "new key works" key_works "$KEY"
    check "admits the old key wasn't removed" logged "Old key NOT removed"
    check "doesn't claim it was" not logged "Old key removed from the server"
}

test_rotate_crlf_pub() {
    printf '%s\r\n' "$(cut -d' ' -f1,2 "$ORIG.pub")" > "$KEY.pub"
    write_config <<< "$SERVER1"
    rotate server1
    check "succeeds" succeeded
    check "new key works" key_works "$KEY"
    check "old key removed from server" not old_key_authorized
}

# --- keys shared between entries ----------------------------------------------

test_shared_with_other_host() {
    write_config <<< "$SERVER1

Host other
    HostName server2
    User srv2
    IdentityFile /home/me/.ssh/../.ssh/k"
    rotate server1
    check "refused" refused
    check "names the other entry" logged "- other"
    check "old key kept" old_key_kept
}

shared_by_catchall() {
    write_config <<< "$SERVER1

Host *
    $1"
    rotate server1
    check "refused" refused
    check "says why" logged "also used by other SSH config entries"
    check "old key kept" old_key_kept
}
test_shared_by_catchall() { shared_by_catchall 'IdentityFile ~/.ssh/k'; }
test_shared_by_catchall_quoted() { shared_by_catchall 'IdentityFile="~/.ssh/k"'; }
test_shared_by_catchall_equals() { shared_by_catchall 'identityfile = ~/.ssh/k'; }

shared_by_other_path() {
    write_config <<< "$SERVER1

Host other
    HostName server2
    User srv2
    IdentityFile $1"
    rotate server1
    check "refused" refused
    check "names the other entry" logged "- other"
    check "old key kept" old_key_kept
}
test_shared_path_pub() { shared_by_other_path '~/.ssh/k.pub'; }   # picks a key in the agent
test_shared_path_env() { shared_by_other_path '${HOME}/.ssh/k'; }
test_shared_path_home_token() { shared_by_other_path '%d/.ssh/k'; }
test_shared_path_user_tilde() { shared_by_other_path '~me/.ssh/k'; }
test_shared_path_host_tokens() { as me ln -s k "$ME/k-server2-srv2-other"; shared_by_other_path '~/.ssh/k-%h-%r-%n'; }

# An entry with no IdentityFile falls back to ssh's default key names.
default_key_config() {
    as me mv "$KEY" "$ME/id_ed25519"; as me mv "$KEY.pub" "$ME/id_ed25519.pub"; KEY=$ME/id_ed25519
    write_config <<< "${SERVER1/ssh\/k/ssh\/id_ed25519}

Host other
    HostName server2
    User srv2
$1"
}
test_shared_default_key() {
    default_key_config ""
    rotate server1
    check "refused" refused
    check "names the other entry" logged "- other"
    check "old key kept" old_key_kept
}
test_shared_default_key_by_pattern() {
    default_key_config "    IdentityFile ~/.ssh/something_else

Host web*
    User srv2"
    rotate server1
    check "refused" refused
    check "names the pattern" logged "- web*"
    check "old key kept" old_key_kept
}
# General settings under "Host *" don't make the default key shared.
test_default_key_with_plain_catchall() {
    default_key_config "    IdentityFile ~/.ssh/something_else

Host *
    ConnectTimeout 15"
    rotate server1
    check "succeeds" succeeded
    check "new key works" key_works "$KEY"
}
test_default_key_not_shared() {
    default_key_config "    IdentityFile ~/.ssh/something_else"
    rotate server1
    check "succeeds" succeeded
    check "new key works" key_works "$KEY"
}

test_shared_through_quoted_include() {
    as me mkdir "$ME/conf files"
    printf 'Host inc\n  HostName server2\n  User srv2\n  IdentityFile ~/.ssh/k\n' > "$ME/conf files/a.conf"
    chown me: "$ME/conf files/a.conf"
    write_config <<< "Include \"conf files/*.conf\"
$SERVER1"
    rotate server1
    check "refused" refused
    check "names the included entry" logged "- inc"
    check "old key kept" old_key_kept
}

test_shared_through_include() {
    as me mkdir "$ME/conf.d"
    printf 'Host inc\n  HostName server2\n  User srv2\n  IdentityFile ~/.ssh/k\n' > "$ME/conf.d/a.conf"
    chown me: "$ME/conf.d/a.conf"
    write_config <<< "Include conf.d/*.conf
$SERVER1"
    rotate server1
    check "refused" refused
    check "names the included entry" logged "- inc"
    check "old key kept" old_key_kept
}

test_shared_in_system_config() {
    mkdir -p /etc/ssh/extra.d
    printf 'Host sys\n  HostName server2\n  User srv2\n  IdentityFile %%d/.ssh/k\n' > /etc/ssh/extra.d/a.conf
    sed -i '1i Include extra.d/*.conf' /etc/ssh/ssh_config
    write_config <<< "$SERVER1"
    rotate server1
    check "refused" refused
    check "names the system entry" logged "- sys"
    check "old key kept" old_key_kept
}

test_shared_unreadable_include() {
    echo "Host z" > "$ME/z"; chmod 000 "$ME/z"
    write_config <<< "$SERVER1
Include z"
    rotate server1
    check "refused" refused
    check "says why" logged "ssh could not resolve the entry"
    check "old key kept" old_key_kept
}

# Without a HostName, each alias on the line is a different server.
test_shared_by_grouped_hosts() {
    write_config <<< "Host server1 server2
    User srv
    IdentityFile ~/.ssh/k"
    rotate server1
    check "refused" refused
    check "names the other host" logged "- server2"
    check "old key kept" old_key_kept
}

test_aliases_of_same_account() {
    write_config <<< "Host server1 s1
    HostName server1
    User srv
    IdentityFile ~/.ssh/k

Host s1b
    HostName server1
    User srv
    IdentityFile ~/.ssh/k"
    rotate s1
    check "succeeds" succeeded
    check "new key works" key_works "$KEY"
}

# --- GitHub, with a stand-in for github.com and gh -----------------------------

# $1: shell code for "gh ssh-key add", with the key file in $3
fake_github() {
    local keys=/home/git/.ssh/authorized_keys
    echo "127.0.0.1 github.com" >> /etc/hosts
    # Like GitHub: greets a bare login, rejects any command, always exits 1
    cat > /usr/local/bin/github-shell <<'X'
#!/bin/bash
if [ -n "$SSH_ORIGINAL_COMMAND" ]; then echo "Invalid command: '$SSH_ORIGINAL_COMMAND'" >&2; exit 1; fi
echo "Hi me! You've successfully authenticated, but GitHub does not provide shell access." >&2
exit 1
X
    cat > /usr/local/bin/gh <<X
#!/bin/bash
case "\$1 \$2" in
    "ssh-key add")    $1 ;;
    "ssh-key delete") echo "\$3" > /tmp/deleted ;;
    "api --paginate") printf '77\t%s\n' '$(cut -d' ' -f1,2 "$ORIG.pub")' ;;
esac
X
    chmod 755 /usr/local/bin/github-shell /usr/local/bin/gh
    install -d -o git -g git /home/git/.ssh; chmod 755 /home/git
    printf 'command="/usr/local/bin/github-shell" %s\n' "$(cat "$ORIG.pub")" > "$keys"
    chmod 666 "$keys"            # the fake gh runs as "me"
    pkill -x sshd; sleep 0.3; start_sshd -o StrictModes=no
    as me sh -c 'ssh-keyscan github.com 2>/dev/null >> ~/.ssh/known_hosts'
    write_config <<< "Host github.com
    HostName github.com
    User git
    IdentityFile ~/.ssh/k"
}

test_github() {
    fake_github 'printf "command=\"/usr/local/bin/github-shell\" %s\n" "$(cat "$3")" >> /home/git/.ssh/authorized_keys'
    rotate github.com
    check "succeeds" succeeded
    check "key replaced" not old_key_kept
    check "old key deleted by id" grep -qx 77 /tmp/deleted
}

test_github_key_not_added() {
    fake_github ':'
    rotate github.com
    check "refused" refused
    check "old key kept" old_key_kept
    check "nothing deleted on GitHub" not test -e /tmp/deleted
}

# --- setup and bootstrap --------------------------------------------------------

# A "Host *" key already logs in; the freshly generated key must still be installed.
test_setup_with_catchall_key() {
    write_config <<< "Host *
    IdentityFile ~/.ssh/k"
    printf nnnn | as me bash "$SCRIPT" --host server1 --user srv >"$LOG" 2>&1; rc=$?
    check "succeeds" succeeded
    check "new key itself works" key_works "$ME/id_ed25519_server1"
    check "existing key still works" key_works "$KEY"
}

test_append_key_creates_file() {
    local APPEND_KEY_CMD
    eval "$(grep '^APPEND_KEY_CMD=' "$SCRIPT")"
    rm -rf /home/srv2/.ssh
    as srv2 sh -c "$APPEND_KEY_CMD" < "$ORIG.pub"
    as srv2 sh -c "$APPEND_KEY_CMD" < "$ORIG.pub"
    check "two clean lines" cmp /home/srv2/.ssh/authorized_keys <(cat "$ORIG.pub" "$ORIG.pub")
    check "mode 600" test "$(stat -c %a /home/srv2/.ssh/authorized_keys)" = 600
}

test_bootstrap_append_no_trailing_newline() {
    local REMOTE_ADD_KEY_SH reply
    eval "$(sed -n "/^read -r -d '' REMOTE_ADD_KEY_SH/,/^REMOTE_ADD_EOF/p" "$SCRIPT")"
    printf %s "$(cat "$ORIG.pub")" | authorize srv
    new_key b
    reply=$(as srv sh -c "$REMOTE_ADD_KEY_SH" < "$ME/b.pub")
    check "reports ADDED" test "$reply" = ADDED
    check "added key works" key_works "$ME/b"
    check "existing key still works" key_works "$KEY"
}

# --- run it ---------------------------------------------------------------------

declare -F "test_$1" >/dev/null || { echo "No such scenario: $1"; exit 2; }
ssh -V
echo "127.0.0.1 server1 server2" >> /etc/hosts
start_sshd
for u in me srv srv2; do install -d -m700 -o "$u" -g "$u" "/home/$u/.ssh"; done
new_key k
cp "$KEY" "$ORIG"; cp "$KEY.pub" "$ORIG.pub"
authorize srv < "$ORIG.pub"; authorize srv2 < "$ORIG.pub"
as me sh -c 'ssh-keyscan server1 server2 2>/dev/null > ~/.ssh/known_hosts'

"test_$1"

if (( failures )); then
    echo "--- ssh-setup output"
    tail -n 40 "$LOG" 2>/dev/null
    exit 1
fi

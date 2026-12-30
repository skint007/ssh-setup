#!/bin/bash

# SSH Key Generator, Rotator, and Config Manager
# Setup:  generate a new SSH key, copy it to a server, and update ~/.ssh/config.
# Rotate: replace the key of an existing ~/.ssh/config entry with a fresh one.
# With --local-user, run as root but install the key/config for another local
# account (e.g. sudo ssh-setup.sh --host x --local-user skint007): the script
# re-execs itself as that user, so ssh and every file it writes act as them.

set -euo pipefail

# Restrict permissions on any files/dirs this script creates (keys, config, temp)
umask 077

# Every ssh this script runs to provision, verify, or clean up a key must reach
# the *intended* host directly. A "Host *" block with ControlMaster/ControlPersist
# leaves a persisted master socket around, and a later ssh to the same name would
# silently ride that master — tunnelling the key copy or the verify to whatever
# host the old connection points at. ControlPath=none forces a fresh connection.
SSH_NOMUX=(-o ControlPath=none)

# Remote command that appends a public key (on stdin) to authorized_keys. If the
# file doesn't end in a newline, a bare "cat >>" would glue the key onto the last
# line, where sshd reads it as part of that key's comment — the append "succeeds"
# but the key never works. One line, run through sh, so the login shell
# (fish, csh, ...) doesn't matter.
APPEND_KEY_CMD="exec sh -c 'umask 077; f=\"\$HOME/.ssh/authorized_keys\"; mkdir -p \"\$HOME/.ssh\" && chmod 700 \"\$HOME/.ssh\" && { [ -z \"\$(tail -c 1 \"\$f\" 2>/dev/null)\" ] || echo >> \"\$f\"; } && cat >> \"\$f\" && chmod 600 \"\$f\"'"

# Print the remote command that removes the key with base64 blob $1 from
# authorized_keys. Same rules: one line, run through sh. Its last line of output
# is REMOVED, ABSENT (key not listed), NOFILE, ONLYKEY (refused: only comments or
# blank lines would be left) or FAILED (file left as it was).
# The sizes are compared because BusyBox grep exits 0 even if the disk fills up
# partway: what was kept plus what was dropped has to cover the whole file.
remove_key_cmd() {
    printf '%s' "exec sh -c 'umask 077; LC_ALL=C; export LC_ALL; f=\"\$HOME/.ssh/authorized_keys\"; t=\"\$f.tmp\"; " \
        "fail() { rm -f \"\$t\"; echo FAILED; exit; }; " \
        "[ -f \"\$f\" ] || { echo NOFILE; exit; }; " \
        "grep -qF \"$1\" \"\$f\"; case \$? in 0) ;; 1) echo ABSENT; exit ;; *) fail ;; esac; " \
        "rm -f \"\$t\" && touch \"\$t\" || fail; " \
        "grep -vF \"$1\" \"\$f\" > \"\$t\"; [ \$? -le 1 ] || fail; " \
        "[ \$((\$(grep -F \"$1\" \"\$f\" | wc -c) + \$(wc -c < \"\$t\"))) -ge \$(wc -c < \"\$f\") ] || fail; " \
        "grep -q \"^[[:space:]]*[^#[:space:]]\" \"\$t\" || { rm -f \"\$t\"; echo ONLYKEY; exit; }; " \
        "mv -f \"\$t\" \"\$f\" || fail; echo REMOVED'"
}

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Function to print colored output
print_info() {
    echo -e "${BLUE}[INFO]${NC} $1"
}

print_success() {
    echo -e "${GREEN}[SUCCESS]${NC} $1"
}

print_warning() {
    echo -e "${YELLOW}[WARNING]${NC} $1"
}

print_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

# Single source of truth for the date tag embedded in key comments (valid for
# grep -E, sed -E, and awk dynamic regexes) and for interpreting "Host" lines
# and config values in awk — every reader/writer below shares these so the
# formats can't drift apart.
DATE_TAG_RE='\((created|rotated) [0-9]{4}-[0-9]{2}-[0-9]{2}\)'
AWK_HOST_FUNCS='
    function host_line_matches(host,   i) {
        for (i = 2; i <= NF; i++) if ($i == host) return 1
        return 0
    }
    function unquote(s) { gsub(/^"|"$/, "", s); return s }
'

# Function to show usage
usage() {
    cat << EOF
Usage: $0 --host <hostname> [OPTIONS]          # set up a new key
       $0 --rotate --alias <name> [OPTIONS]    # rotate an existing key
       $0 --check-age [--max-age <days>]       # find keys due for rotation
       $0 --remove-key --host <name> [OPTIONS] # remove a key from a server
       $0 --bootstrap <machine> --host <name>  # set up ANOTHER machine's access

Generate an SSH key, copy it to a server, and update ~/.ssh/config.
With --rotate, replace the key of an existing config entry in place.
With --check-age, list managed keys by age and offer to rotate old ones.
With --remove-key, delete a public key from a server's authorized_keys.
With --bootstrap, give a different machine access to servers this one can reach.

OPTIONS:
    -h, --host          Target hostname or IP address (required for setup)
    -u, --user          Username for SSH connection (default: the local user)
    --local-user        Local account to install the key and SSH config for
                        (default: the user running the script). Run as root to
                        install for another user, e.g. --local-user skint007;
                        the script re-execs itself as that user.
    -p, --port          SSH port (default: 22)
    -n, --name          Key name identifier (default: hostname)
    -c, --comment       Comment for the SSH key (default: user@hostname)
    -t, --type          Key type: ed25519, rsa, ecdsa (default: ed25519)
    -b, --bits          Key bits for RSA keys (default: 4096)
    --alias             SSH config Host alias (default: hostname)
    --rotate            Rotate the key of an existing entry (selected by --alias
                        or --host): generate a fresh key matching the old one,
                        install it, verify it, then remove the old key from the
                        server. Reuses the entry's HostName/User/Port. GitHub
                        hosts are rotated via the gh CLI (needs gh with the
                        admin:public_key scope) instead of authorized_keys.
    --check-age         List every key referenced by ~/.ssh/config with its age
                        (from the date tag in the key comment, or file mtime)
                        and offer to rotate any due for rotation
    --max-age           Days before a key counts as due for rotation
                        (default: 90; used with --check-age)
    --remove-key        Remove a public key from a server's authorized_keys (the
                        inverse of installing one). Target with --host or --alias
                        (an --alias reuses the entry's HostName/User/Port and
                        authenticates with its key). Refuses to remove the last
                        remaining key so you can't lock yourself out.
    --pubkey            Public key file to remove (with --remove-key).
                        Default: ~/.ssh/id_ed25519.pub
    --key               Literal public key string to remove instead of a file,
                        e.g. --key 'ssh-ed25519 AAAA...' (with --remove-key)
    --bootstrap         Machine to set up access FOR, using this machine's
                        existing access to the servers. The keypair is generated
                        on that machine (no private key is ever copied), the
                        public key is installed on each server from here, the
                        Host entry is written on that machine, and the machine
                        itself verifies the connection. Target servers with
                        --host and/or --hosts-file.
    --hosts-file        File listing servers to bootstrap, one "[user@]host[:port]"
                        per line; blank lines and "#" comments are ignored
    --domain            Domain suffix appended to any bare (dotless) server name,
                        e.g. --domain tail1234.ts.net
    --help              Show this help message

Note: -h means --host, not help. Use --help for this message.

EXAMPLES:
    $0 --host example.com --user myuser
    $0 -h 192.168.1.100 -u admin -p 2222 -n homeserver
    $0 --host github.com --user git --alias github --name github
    $0 --rotate --alias homeserver
    $0 --check-age --max-age 180
    $0 --remove-key --host homeserver                        # remove your default key
    $0 --remove-key --alias homeserver --pubkey ~/.ssh/id_ed25519_old.pub
    $0 --bootstrap newbox --host server1 --alias server1
    $0 --bootstrap newbox --hosts-file servers.txt --domain tail1234.ts.net
    sudo $0 --host example.com --local-user skint007

EOF
}

# Return success if a "Host" line in file $2 lists alias $1 as one of its
# patterns. Exact token comparison keeps regex/glob aliases (e.g. *.example.com)
# safe and matches multi-alias "Host a b c" lines correctly.
host_exists() {
    awk -v host="$1" "$AWK_HOST_FUNCS"'
        /^[[:space:]]*[Hh]ost[[:space:]]/ { if (host_line_matches(host)) { found = 1; exit } }
        END { exit found ? 0 : 1 }
    ' "$2"
}

# Print the value of SSH config keyword $2 from the Host block whose alias is $1
# (read from $SSH_CONFIG). Handles the space-separated form this tool writes;
# surrounding double quotes (legal ssh_config syntax) are stripped.
config_get() {
    awk -v host="$1" -v key="$2" "$AWK_HOST_FUNCS"'
        /^[[:space:]]*[Hh]ost[[:space:]]/ { inblk = host_line_matches(host); next }
        inblk && tolower($1) == tolower(key) {
            $1 = ""; sub(/^[[:space:]]+/, ""); print unquote($0); exit
        }
    ' "$SSH_CONFIG"
}

# Print the epoch time key $1 was created or last rotated: prefers the
# "(created YYYY-MM-DD)"/"(rotated YYYY-MM-DD)" tag this script embeds in the
# key comment, falling back to the key file's mtime — private key first, then
# the .pub (rotation rewrites both, so mtime tracks rotation even for untagged
# keys). Fails only if neither file exists.
key_stamp_epoch() {
    local key="$1" d="" epoch=""
    if [[ -f "$key.pub" ]]; then
        d=$(grep -oE "$DATE_TAG_RE" "$key.pub" \
            | tail -n1 | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}') || true
        # A tag that is not a real calendar date (e.g. 2026-13-45) falls
        # through to the mtime fallback instead of erroring out.
        if [[ -n "$d" ]] && epoch=$(date -d "$d" +%s 2>/dev/null); then
            echo "$epoch"
            return 0
        fi
    fi
    if [[ -f "$key" ]]; then
        stat -c %Y "$key"
    elif [[ -f "$key.pub" ]]; then
        stat -c %Y "$key.pub"
    else
        return 1
    fi
}

# Strip any "(created ...)"/"(rotated ...)" date tag from a key comment, so a
# fresh tag can be appended without stacking one per rotation.
strip_date_tag() {
    sed -E "s/ *${DATE_TAG_RE}//g" <<< "$1"
}

# Show the age of every key referenced by a Host entry in ~/.ssh/config and
# offer to rotate each one older than MAX_AGE_DAYS.
do_check_age() {
    local now alias file key epoch age status color stamp entries hostw
    local due=() failed=()

    if [[ ! -f "$SSH_CONFIG" ]]; then
        print_error "No SSH config found at $SSH_CONFIG."
        return 1
    fi

    # "alias<TAB>identityfile" per Host block: the first non-glob alias
    # represents the block (so "Host *.x.com myhost" is still listed), the
    # first IdentityFile wins, and quoted paths are unquoted. Collected up
    # front so an awk failure is a hard error, not a silently empty report.
    if ! entries=$(awk "$AWK_HOST_FUNCS"'
        /^[[:space:]]*[Hh]ost[[:space:]]/ {
            alias = ""; idf = 0
            for (i = 2; i <= NF; i++) if ($i !~ /[*?]/) { alias = $i; break }
            next
        }
        alias != "" && !idf && tolower($1) == "identityfile" {
            idf = 1
            $1 = ""; sub(/^[[:space:]]+/, "")
            print alias "\t" unquote($0)
        }
    ' "$SSH_CONFIG"); then
        print_error "Could not parse $SSH_CONFIG."
        return 1
    fi
    if [[ -z "$entries" ]]; then
        print_info "No Host entries with an IdentityFile found in $SSH_CONFIG."
        return 0
    fi

    # Size the HOST column to the widest alias (printf never truncates, so a
    # fixed width would let long hostnames overflow and shove later columns out
    # of alignment). Floor at the "HOST" header width so short lists stay tidy.
    hostw=$(awk -F'\t' 'BEGIN { m = 4 } length($1) > m { m = length($1) } END { print m }' <<< "$entries")

    now=$(date +%s)
    print_info "Checking key ages (rotation due after $MAX_AGE_DAYS days):"
    echo
    printf '  %-*s %-12s %6s  %-14s %s\n' "$hostw" "HOST" "CREATED" "AGE" "STATUS" "KEY"

    while IFS=$'\t' read -r alias file; do
        key="${file/#\~/$HOME}"
        if epoch=$(key_stamp_epoch "$key"); then
            age=$(( (now - epoch) / 86400 ))
            stamp=$(date -d "@$epoch" +%Y-%m-%d)
            if (( age < 0 )); then
                # A tag in the future (typo, clock skew) would read as a huge
                # negative age and count as "ok" forever — flag it instead.
                age=0
                color="$YELLOW"; status="future date?"
            elif (( age >= MAX_AGE_DAYS )); then
                color="$RED"; status="rotation due"
                due+=("$alias")
            else
                color="$GREEN"; status="ok"
            fi
            printf "  %-*s %-12s %6s  ${color}%-14s${NC} %s\n" \
                "$hostw" "$alias" "$stamp" "${age}d" "$status" "$key"
        else
            printf "  %-*s %-12s %6s  ${YELLOW}%-14s${NC} %s\n" \
                "$hostw" "$alias" "-" "-" "key missing" "$key"
        fi
    done <<< "$entries"

    echo
    if (( ${#due[@]} == 0 )); then
        print_success "No keys are due for rotation."
        return 0
    fi

    print_warning "${#due[@]} key(s) due for rotation."
    for alias in "${due[@]}"; do
        # A bare `read` failing (e.g. EOF on a piped/exhausted stdin) would trip
        # set -e and kill the batch mid-way; treat any read failure as "stop".
        if ! read -p "Rotate '$alias' now? (y/N): " -n 1 -r; then
            echo
            print_info "No more input; stopping."
            break
        fi
        echo
        if [[ $REPLY =~ ^[Yy]$ ]]; then
            # Feed do_rotate its stdin from /dev/null so nothing inside it
            # (notably ssh-copy-id, which reads the terminal) can swallow the
            # remaining "Rotate?" answers and strand the rest of the batch.
            if ! do_rotate "$alias" </dev/null; then
                print_error "Rotation of '$alias' failed; continuing with the rest."
                failed+=("$alias")
            fi
            echo
        fi
    done
    if (( ${#failed[@]} > 0 )); then
        print_error "${#failed[@]} rotation(s) failed: ${failed[*]}"
        return 1
    fi
    return 0
}

# Timestamped backup of the SSH config, taken only immediately before a write.
# At most one backup per run, so it always captures the pre-run state (a
# --check-age run rotating several keys doesn't leave a trail of backups).
CONFIG_BACKED_UP=false
backup_config() {
    local backup
    [[ "$CONFIG_BACKED_UP" == true ]] && return 0
    CONFIG_BACKED_UP=true
    backup="$SSH_CONFIG.backup.$(date +%Y%m%d_%H%M%S)"
    cp "$SSH_CONFIG" "$backup"
    print_info "Backup of SSH config created: $backup"
}

# Refresh the date tag in the comment line heading the Host block for alias $1,
# so the config itself shows when the key was last rotated. Comment-only edit:
# entries without a heading comment are left untouched.
CONFIG_COMMENT_TAGGED=false
update_config_comment() {
    local target="$1" tmp
    tmp=$(mktemp)
    DATE_TAG_RE="$DATE_TAG_RE" awk -v host="$target" -v date="$(date +%Y-%m-%d)" "$AWK_HOST_FUNCS"'
        { lines[NR] = $0 }
        !done && /^[[:space:]]*[Hh]ost[[:space:]]/ {
            if (host_line_matches(host) && NR > 1 && lines[NR-1] ~ /^[[:space:]]*#/) {
                gsub(" *" ENVIRON["DATE_TAG_RE"], "", lines[NR-1])
                lines[NR-1] = lines[NR-1] " (rotated " date ")"
                done = 1
            }
        }
        END { for (k = 1; k <= NR; k++) print lines[k] }
    ' "$SSH_CONFIG" > "$tmp" || { rm -f "$tmp"; return 0; }
    if ! cmp -s "$tmp" "$SSH_CONFIG"; then
        backup_config
        mv "$tmp" "$SSH_CONFIG"
        chmod 600 "$SSH_CONFIG"
        CONFIG_COMMENT_TAGGED=true
        print_info "Config comment updated with the rotation date."
    else
        rm -f "$tmp"
    fi
}

# Copy config from file $1 to $2, inserting $CONFIG_ENTRY before the first
# universal "Host *" catch-all block (backing up over the comment/blank lines
# that head it). SSH config is first-match-wins, so a specific Host placed after
# a catch-all can be shadowed by any User/IdentityFile/ProxyJump it sets — keep
# specifics above "Host *". Falls back to appending when there is no catch-all.
insert_config_entry() {
    CONFIG_ENTRY="$CONFIG_ENTRY" awk '
        function is_catchall(   i) { for (i = 2; i <= NF; i++) if ($i == "*") return 1; return 0 }
        { lines[NR] = $0 }
        !done && /^[[:space:]]*[Hh]ost[[:space:]]/ && is_catchall() {
            insat = (runstart > 0 ? runstart : NR); done = 1
        }
        /^[[:space:]]*#/ || /^[[:space:]]*$/ { if (runstart == 0) runstart = NR; next }
        { runstart = 0 }
        END {
            for (k = 1; k <= NR; k++) {
                if (done && k == insat) print ENVIRON["CONFIG_ENTRY"]
                print lines[k]
            }
            if (!done) print ENVIRON["CONFIG_ENTRY"]
        }
    ' "$1" > "$2"
}

# Recommended "Host *" defaults. Connection multiplexing (ControlMaster/Path/
# Persist) reuses a single connection so scripts that fire many SSH sessions in
# quick succession don't get rate-limited or locked out by the server's
# MaxStartups; the ServerAlive/ConnectTimeout settings keep long or idle
# sessions healthy. Order is the order they'll be written.
RECOMMENDED_CATCHALL=(
    "ConnectTimeout 15"
    "ServerAliveInterval 10"
    "ServerAliveCountMax 2"
    "StrictHostKeyChecking no"
    "ControlMaster auto"
    "ControlPath /tmp/ssh-%r@%h:%p"
    "ControlPersist 300"
)

# Return success if the first universal "Host *" block in $SSH_CONFIG already
# sets keyword $1 (case-insensitive), so we only offer to add what's missing.
catchall_has_keyword() {
    awk -v key="$1" "$AWK_HOST_FUNCS"'
        /^[[:space:]]*[Hh]ost[[:space:]]/ { inblk = host_line_matches("*"); next }
        inblk && tolower($1) == tolower(key) { found = 1; exit }
        END { exit found ? 0 : 1 }
    ' "$SSH_CONFIG"
}

# During setup, make sure the user has a sensible "Host *" catch-all. If none
# exists, offer to add the full recommended block; if one exists but is missing
# some recommended settings, offer to add just those. Purely advisory — every
# change is behind a prompt, and a complete block is left untouched (and silent).
ensure_catchall_block() {
    local line kw tmp
    local missing=()

    if [[ ! -f "$SSH_CONFIG" ]] || ! host_exists '*' "$SSH_CONFIG"; then
        print_info "No 'Host *' defaults block found in your SSH config."
        echo "  A catch-all with connection multiplexing + keepalives keeps rapid,"
        echo "  repeated SSH connections from being rate-limited or locked out."
        echo "  Proposed block:"
        echo
        echo "    Host *"
        printf '        %s\n' "${RECOMMENDED_CATCHALL[@]}"
        echo
        read -p "Add this 'Host *' block to your SSH config? (y/N): " -n 1 -r
        echo
        if [[ $REPLY =~ ^[Yy]$ ]]; then
            [[ -f "$SSH_CONFIG" ]] && backup_config
            {
                [[ -s "$SSH_CONFIG" ]] && printf '\n'
                printf 'Host *\n'
                printf '    %s\n' "${RECOMMENDED_CATCHALL[@]}"
            } >> "$SSH_CONFIG"
            chmod 600 "$SSH_CONFIG"
            print_success "Added 'Host *' defaults block."
        else
            print_info "Left SSH config defaults unchanged."
        fi
        return 0
    fi

    # Block exists — collect any recommended settings it doesn't already have.
    for line in "${RECOMMENDED_CATCHALL[@]}"; do
        kw=${line%% *}
        catchall_has_keyword "$kw" || missing+=("$line")
    done
    (( ${#missing[@]} == 0 )) && return 0   # already complete; stay quiet

    print_warning "Your 'Host *' block is missing recommended setting(s):"
    printf '        %s\n' "${missing[@]}"
    read -p "Add the missing setting(s) to your 'Host *' block? (y/N): " -n 1 -r
    echo
    if [[ $REPLY =~ ^[Yy]$ ]]; then
        backup_config
        tmp=$(mktemp)
        # Insert the missing directives right after the first "Host *" line.
        MISSING_LINES="$(printf '    %s\n' "${missing[@]}")" \
        awk "$AWK_HOST_FUNCS"'
            !added && /^[[:space:]]*[Hh]ost[[:space:]]/ && host_line_matches("*") {
                # $(...) strips the trailing newline, so re-add it here to keep
                # the last injected directive on its own line.
                print; printf "%s\n", ENVIRON["MISSING_LINES"]; added = 1; next
            }
            { print }
        ' "$SSH_CONFIG" > "$tmp"
        mv "$tmp" "$SSH_CONFIG"
        chmod 600 "$SSH_CONFIG"
        print_success "Updated 'Host *' block with the missing setting(s)."
    else
        print_info "Left 'Host *' block unchanged."
    fi
}

# Return success if hostname $1 is GitHub (github.com, or a *.github.com host
# such as ssh.github.com). GitHub gives no shell, so its keys can't be rotated
# over the authorized_keys path — do_rotate routes these through the gh CLI.
is_github_host() {
    local h="${1,,}"
    [[ "$h" == "github.com" || "$h" == *.github.com ]]
}

# Preflight the GitHub CLI before a GitHub rotation: gh must be installed,
# authenticated, and hold the admin:public_key scope (needed to add/remove keys).
# Probing the API is the reliable scope test — `gh ssh-key list` only prints a
# warning but can still exit 0 without the scope, whereas `gh api` fails hard.
gh_preflight() {
    if ! command -v gh >/dev/null 2>&1; then
        print_error "This entry is a GitHub host; rotating its key needs the GitHub CLI (gh)."
        print_warning "Install it (e.g. 'pacman -S github-cli') and run 'gh auth login', then retry."
        return 1
    fi
    if ! gh auth status >/dev/null 2>&1; then
        print_error "The GitHub CLI is not authenticated. Run 'gh auth login' and retry."
        return 1
    fi
    if ! gh api user/keys >/dev/null 2>&1; then
        print_error "The GitHub CLI lacks the 'admin:public_key' scope needed to manage SSH keys."
        print_warning "Grant it with: gh auth refresh -h github.com -s admin:public_key"
        return 1
    fi
    return 0
}

# Rotation connects by config alias, so what it installs and verifies is what
# "ssh <alias>" will use. Switch off the interactive extras an entry may carry: a
# RemoteCommand would clash with ours, a busy forwarded port could fail us, and with
# a forced TTY the key install would wait forever for the end of its input.
ROTATE_SSH_OPTS=("${SSH_NOMUX[@]}" -o RemoteCommand=none -o RequestTTY=no -o ClearAllForwardings=yes)

# Put the old key pair (set aside as $2) back at $1 and drop what is left of the
# new pair $3, wherever the swap got to. Fails if there is no old private key.
undo_key_swap() {
    [[ -f "$2" ]] || return 1
    mv -f "$2" "$1"
    if [[ -f "$2.pub" ]]; then mv -f "$2.pub" "$1.pub"; fi
    rm -f "$3" "$3.pub"
}

# Return success only if private key $1 ITSELF logs in to $2 (user@host) on port
# $3 of provider $4 ("ssh" or "github"). A zero exit from "ssh -i key" doesn't prove that: IdentityFile is
# cumulative, so ssh also offers every key the config lists for the host (the one
# being rotated out, or a "Host *" key) and IdentitiesOnly doesn't stop it. So
# read from ssh's debug output which key the server accepted. The user's config
# stays in effect, since proxies and host-key settings may be needed to connect.
# IdentityAgent=none because agent-held keys are offered ahead of -i.
key_authenticates() {
    local key="$1" dest="$2" port="$3" provider="$4" fp out rc=0
    local remote_cmd=(true)

    # GitHub answers any command with an error; only a bare login gets the
    # greeting we look for below.
    [[ "$provider" == github ]] && remote_cmd=()

    fp=$(ssh-keygen -l -E sha256 -f "$key.pub" 2>/dev/null | awk '{print $2}') || return 1
    [[ "$fp" == SHA256:* ]] || return 1

    # -n: don't let ssh consume our stdin — a --check-age batch reads its
    # "Rotate?" answers from the same terminal after this call returns.
    # -vv: OpenSSH before 8.0 only prints the accepted fingerprint at that level.
    out=$(ssh "${ROTATE_SSH_OPTS[@]}" -vv -n -T -i "$key" -p "$port" -o IdentitiesOnly=yes \
            -o IdentityAgent=none -o PreferredAuthentications=publickey \
            -o FingerprintHash=sha256 -o BatchMode=yes -o ConnectTimeout=10 \
            "$dest" ${remote_cmd[@]+"${remote_cmd[@]}"} 2>&1) || rc=$?

    # GitHub closes the session with exit status 1 even on success, so key off
    # its "successfully authenticated" banner instead of the exit code.
    if [[ "$provider" == github ]]; then
        grep -qi "successfully authenticated" <<< "$out" || return 1
    else
        (( rc == 0 )) || return 1
    fi

    # The last key ssh tried is the one that logged in, so it must be ours and have
    # been accepted. A key can be accepted and then have its signature rejected, and
    # a key without a .pub is used straight away, with no "accepts" line. (A
    # ProxyJump hop inherits -vv, but reports its own keys earlier.)
    awk -v fp="$fp" '
        { sub(/\r$/, "") }   # ssh ends its debug lines with CRLF
        /Offering public key:|Trying private key:/ { ours = 0 }
        /Server accepts key:|input_userauth_pk_ok:/ && /SHA256:/ {
            ours = 0
            for (i = 1; i <= NF; i++) if ($i == fp) ours = 1
        }
        END { exit ours ? 0 : 1 }
    ' <<< "$out"
}

# awk helpers that split an ssh_config line the way ssh does: "Keyword value" or
# "Keyword = value", arguments optionally quoted, "#" starting a trailing comment.
AWK_SSH_ARGS='
    function ssh_keyword(line) {
        sub(/^[[:space:]]+/, "", line)
        return match(line, /^[A-Za-z]+/) ? tolower(substr(line, 1, RLENGTH)) : ""
    }
    function ssh_args(line, args,   n, t) {
        sub(/^[[:space:]]*[A-Za-z]+[[:space:]]*=?[[:space:]]*/, "", line)
        while (match(line, /"[^"]*"|\047[^\047]*\047|[^[:space:]]+/)) {
            t = substr(line, RSTART, RLENGTH); line = substr(line, RSTART + RLENGTH)
            if (t ~ /^#/) break
            if (t ~ /^".*"$/ || t ~ /^\047.*\047$/) t = substr(t, 2, length(t) - 2)
            args[++n] = t
        }
        return n + 0
    }
'

# Expand "~", ${VAR} and %-tokens in ssh_config path $1 as ssh would. The tokens
# that depend on the connection are only expanded given a config alias in $2.
expand_ssh_path() {
    local path="$1" alias="${2:-}" out="" token var home
    case "$path" in
        \~/*) path="$HOME/${path:2}" ;;
        \~*)  home="${path%%/*}"
               home=$(getent passwd "${home:1}" | cut -d: -f6) || home=""
               [[ -n "$home" ]] && path="$home/${path#*/}" ;;
    esac
    if [[ -n "$alias" && "$path" == *%[hpr]* ]]; then
        resolve_ssh_config "$alias" || alias=""
    fi
    while [[ "$path" =~ ^([^%\$]*)(%.|\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$)(.*)$ ]]; do
        out+="${BASH_REMATCH[1]}"; token="${BASH_REMATCH[2]}"
        var="${BASH_REMATCH[3]}"; path="${BASH_REMATCH[4]}"
        case "$token" in
            '${'*) out+="${!var-}" ;;
            %%)    out+="%" ;;
            %d)    out+="$HOME" ;;
            %u)    out+="$CURRENT_USER" ;;
            %h)    out+="${alias:+$CFG_HOSTNAME}" ;;
            %n)    out+="$alias" ;;
            %p)    out+="${alias:+$CFG_PORT}" ;;
            %r)    out+="${alias:+$CFG_USER}" ;;
            *)     out+="$token" ;;
        esac
    done
    printf '%s\n' "$out$path"
}

# Print ssh config file $1 and, recursively, every file it Includes. Relative
# Includes are looked up in $2.
config_files() {
    local file="$1" base="$2" depth="${3:-0}" pattern
    [[ -f "$file" ]] && (( depth < 16 )) || return 0
    printf '%s\n' "$file"
    while IFS= read -r pattern; do
        pattern=$(expand_ssh_path "$pattern")
        [[ "$pattern" == /* ]] || pattern="$base/$pattern"
        while IFS= read -r file; do
            config_files "$file" "$base" $((depth + 1))
        done < <(compgen -G "$pattern")
    done < <(awk "$AWK_SSH_ARGS"'
        ssh_keyword($0) == "include" { n = ssh_args($0, a); for (i = 1; i <= n; i++) print a[i] }
    ' "$file")
}

# Print the IdentityFile paths ssh would use with arguments $@.
identity_files() {
    ssh -G "$@" 2>/dev/null | awk 'tolower($1) == "identityfile" { sub(/^[^ ]+ /, ""); print }'
}

# Return success if one of the key paths on stdin, as used by alias $2, is file $1
# or its .pub, which an entry can name to pick that key from the agent.
paths_include() {
    local path
    while IFS= read -r path; do
        path=$(readlink -m -- "$(expand_ssh_path "$path" "${2:-}")")
        [[ "$path" == "$1" || "$path" == "$1.pub" ]] && return 0
    done
    return 1
}

# Print where a connection to config alias $1 ends up, for comparing two aliases.
# All of GitHub counts as one place: a key belongs to a single account there.
ssh_destination() {
    resolve_ssh_config "$1" || return 1
    if is_github_host "$CFG_HOSTNAME"; then
        echo github
    else
        printf '%s\n' "$CFG_USER@${CFG_HOSTNAME,,}:$CFG_PORT $CFG_PROXYJUMP $CFG_PROXYCOMMAND"
    fi
}

# Print every other config entry that uses key file $2 to log in somewhere other
# than alias $1 does. Rotation only installs the new key on $1's server, so these
# would lose access. Patterns and Match blocks can cover any host, so they always
# count; further aliases for the same account on the same server don't.
other_key_users() {
    local target="$1" key target_dest file name path alias probe implicit default_key=false
    key=$(readlink -m -- "$2")
    target_dest=$(ssh_destination "$target") || target_dest=""
    # Entries that name no key at all use ssh's defaults (~/.ssh/id_ed25519, ...).
    paths_include "$key" < <(identity_files -F /dev/null localhost) && default_key=true

    # One "entry<TAB>path" line per IdentityFile, with an empty path for a Host
    # block that has none. Skip the latter in system files: those are stock
    # helpers (systemd ships "Host machine/*" and more), not logins of the user's.
    while IFS= read -r file; do
        implicit=1
        [[ "$file" == /etc/* ]] && implicit=0
        awk -v implicit="$implicit" "$AWK_SSH_ARGS"'
            function end_block(   i) {
                if (implicit && is_host && !found) for (i = 1; i <= n; i++) print names[i] "\t"
                is_host = found = n = 0
            }
            BEGIN { n = 1; names[1] = "* (settings outside any Host block)" }
            { kw = ssh_keyword($0) }
            kw == "host" {
                end_block(); is_host = 1
                m = ssh_args($0, a)
                for (i = 1; i <= m; i++) if (a[i] !~ /^!/) names[++n] = a[i]
            }
            kw == "match" { end_block(); $1 = $1; n = 1; names[1] = $0 }
            kw == "identityfile" && ssh_args($0, a) {
                found = 1
                for (i = 1; i <= n; i++) print names[i] "\t" a[1]
            }
            END { end_block() }
        ' "$file"
    done < <(config_files "$SSH_CONFIG" "$SSH_DIR"; config_files /etc/ssh/ssh_config /etc/ssh) | while IFS=$'\t' read -r name path; do
        [[ "$name" == "$target" ]] && continue
        alias="$name"
        [[ "$name" == *[*?\ ]* ]] && alias=""
        if [[ -n "$path" ]]; then
            paths_include "$key" "$alias" <<< "$path" || continue
        else
            # A bare "Host *" is general settings and names no server. For any other
            # pattern, look up a made-up host that matches it.
            [[ "$default_key" == true && "$name" != "*" ]] || continue
            probe="${name//[*?]/x}"
            paths_include "$key" "$probe" < <(identity_files "$probe") || continue
        fi
        if [[ -n "$alias" && -n "$target_dest" \
                && "$(ssh_destination "$alias")" == "$target_dest" ]]; then
            continue
        fi
        printf '%s\n' "$name"
    done | sort -u
}

# Rotate the key for an existing config entry, replacing it in place. Returns
# non-zero (without touching the old key) if anything before the swap fails, so
# a failed rotation can never lock you out.
do_rotate() {
    local target hostname user port old_key old_pub old_blob old_type old_comment line
    local key_type bits new_key new_comment installed old_deleted result
    local provider="ssh" old_id old_removed=false backup_key shared

    # Per-rotation flag, reset here so a --check-age batch can't carry a stale
    # "tagged" state from an earlier rotation into this one's summary.
    CONFIG_COMMENT_TAGGED=false

    target="${1:-${ALIAS:-$HOST}}"
    if [[ -z "$target" ]]; then
        print_error "Rotate needs an entry to act on. Use --alias <name> (or --host)."
        usage
        return 1
    fi

    if [[ ! -f "$SSH_CONFIG" ]] || ! host_exists "$target" "$SSH_CONFIG"; then
        print_error "No SSH config entry found for '$target'. Run setup for it first."
        return 1
    fi

    # Ask ssh where the alias leads: a User or Port inherited from "Host *" counts
    # too, and rotating some other account's key would cut this one off.
    if ! resolve_ssh_config "$target"; then
        print_error "ssh could not resolve the entry '$target'. Check it with: ssh -G $target"
        return 1
    fi
    hostname="$CFG_HOSTNAME"; user="$CFG_USER"; port="$CFG_PORT"
    old_key=$(config_get "$target" IdentityFile)
    old_key="${old_key/#\~/$HOME}"

    if [[ -z "$old_key" ]]; then
        print_error "Entry '$target' has no IdentityFile; cannot determine the key to rotate."
        return 1
    fi

    # The key file is replaced in place, so anything else relying on it would be
    # cut off. Refuse before generating or installing anything.
    if ! shared=$(other_key_users "$target" "$old_key"); then
        print_error "Could not read all of your SSH config to check whether this key is shared. Aborting; nothing changed."
        return 1
    fi
    if [[ -n "$shared" ]]; then
        print_error "Not rotating '$target': its key is also used by other SSH config entries."
        echo "  Key: $old_key"
        while IFS= read -r line; do echo "    - $line"; done <<< "$shared"
        print_warning "Rotating replaces that file but only updates '$target', so the rest would lose access."
        print_info "Give '$target' its own key first (run setup with --host, --alias and a new --name), then rotate that."
        print_info "If these are all the same server, give them the same HostName, User and Port."
        return 1
    fi

    # GitHub gives no shell, so the authorized_keys rotation path can't work.
    # Detect it and drive rotation through the GitHub API via the gh CLI instead.
    # The SSH username to GitHub is always "git", regardless of the config's User.
    if is_github_host "$hostname"; then
        provider="github"
        user="git"
        gh_preflight || return 1
    fi

    print_info "Rotating SSH key for '$target' ($user@$hostname:$port)"
    echo "  Current key: $old_key"
    echo

    # Recover the old public key (derive it from the private key if .pub is gone)
    old_pub="$old_key.pub"
    if [[ ! -f "$old_pub" && -f "$old_key" ]]; then
        print_info "Public key missing; deriving it from the private key."
        ssh-keygen -y -f "$old_key" > "$old_pub" 2>/dev/null || true
        [[ -f "$old_pub" ]] && chmod 644 "$old_pub"
    fi

    if [[ -f "$old_pub" ]]; then
        old_type=$(awk '{print $1}' "$old_pub")
        old_blob=$(tr -d '\r' < "$old_pub" | awk '{print $2}')
        old_comment=$(tr -d '\r' < "$old_pub" | cut -d' ' -f3-)
    else
        old_type=""
        old_blob=""
        old_comment=""
        print_warning "Old public key unavailable; it cannot be auto-removed from the server."
    fi

    # Match the new key's type/size to the old one
    if [[ -f "$old_pub" ]]; then
        case "$(awk '{print $1}' "$old_pub")" in
            ssh-ed25519)               key_type="ed25519" ;;
            ssh-rsa)                   key_type="rsa" ;;
            ecdsa-sha2-*)              key_type="ecdsa" ;;
            sk-ssh-ed25519*|sk-ecdsa*) print_error "FIDO/hardware-backed keys can't be rotated by this script."; return 1 ;;
            *)                         key_type="ed25519" ;;
        esac
        bits=$(ssh-keygen -l -f "$old_pub" 2>/dev/null | awk '{print $1}') || bits=""
    else
        case "$old_key" in
            *id_rsa_*)   key_type="rsa";   bits=4096 ;;
            *id_ecdsa_*) key_type="ecdsa"; bits=521 ;;
            *)           key_type="ed25519"; bits="" ;;
        esac
    fi

    # Replace any existing date tag so repeat rotations don't stack them
    old_comment=$(strip_date_tag "$old_comment")
    new_comment="${old_comment:-$target} (rotated $(date +%Y-%m-%d))"
    new_key="$old_key.rotated.$$"
    rm -f "$new_key" "$new_key.pub"

    print_info "Generating new $key_type key..."
    case "$key_type" in
        ed25519) ssh-keygen -t ed25519 -C "$new_comment" -f "$new_key" -N "" ;;
        rsa)     ssh-keygen -t rsa -b "${bits:-4096}" -C "$new_comment" -f "$new_key" -N "" ;;
        ecdsa)   ssh-keygen -t ecdsa -b "${bits:-521}" -C "$new_comment" -f "$new_key" -N "" ;;
    esac
    if [[ ! -f "$new_key" ]]; then
        print_error "Failed to generate the new key."
        return 1
    fi
    chmod 600 "$new_key"; chmod 644 "$new_key.pub"

    installed=false
    if [[ "$provider" == github ]]; then
        # Register the new public key on the account; gh uses its own token, so
        # this works even when the old private key is already gone.
        print_info "Adding the new public key to your GitHub account..."
        if gh ssh-key add "$new_key.pub" --title "$new_comment"; then
            installed=true
        fi
    else
        # Install the new public key, preferring the old key for non-interactive auth
        print_info "Installing new public key on $user@$hostname:$port..."
        if [[ -f "$old_key" ]] && ssh "${ROTATE_SSH_OPTS[@]}" -i "$old_key" -p "$port" \
                -o IdentitiesOnly=yes -o BatchMode=yes "$user@$target" \
                "$APPEND_KEY_CMD" \
                < "$new_key.pub"; then
            installed=true
        # -f skips ssh-copy-id's "already installed?" login, which any other key in
        # the config can satisfy — it would then skip the install and report success.
        elif command -v ssh-copy-id >/dev/null 2>&1 && \
                ssh-copy-id -f "${ROTATE_SSH_OPTS[@]}" -i "$new_key.pub" -p "$port" "$user@$target"; then
            installed=true
        elif ssh "${ROTATE_SSH_OPTS[@]}" -p "$port" "$user@$target" \
                "$APPEND_KEY_CMD" \
                < "$new_key.pub"; then
            installed=true
        fi
    fi
    if [[ "$installed" != true ]]; then
        print_error "Could not install the new key. Aborting; nothing changed."
        rm -f "$new_key" "$new_key.pub"
        return 1
    fi
    print_success "New public key installed."

    # Verify the new key BEFORE removing the old one, so a failure can't lock us out
    print_info "Verifying the new key works..."
    if ! key_authenticates "$new_key" "$user@$target" "$port" "$provider"; then
        print_error "The new key did not authenticate. Aborting rotation; the old key is untouched."
        print_info "(Logging in with some other key from your SSH config or agent doesn't count.)"
        print_warning "An unused public key may have been added to the ${provider/ssh/server}; remove it manually if desired."
        rm -f "$new_key" "$new_key.pub"
        return 1
    fi
    print_success "New key verified."

    # Move the new key into the old one's place (the IdentityFile path is
    # unchanged: no config edit), but keep the old key until the new one has
    # logged in from there. This check has to come BEFORE the server-side cleanup:
    # once that has started, the old key may be gone from the server, so putting
    # it back would no longer be safe.
    old_deleted=false
    backup_key="$old_key.pre-rotate.$$"
    # If we are killed in between (Ctrl-C, a dropped terminal), put the old key back.
    trap 'undo_key_swap "$old_key" "$backup_key" "$new_key"; exit 129' HUP
    trap 'undo_key_swap "$old_key" "$backup_key" "$new_key"; exit 130' INT
    trap 'undo_key_swap "$old_key" "$backup_key" "$new_key"; exit 143' TERM
    if [[ -f "$old_key" ]] && ! mv "$old_key" "$backup_key"; then
        trap - HUP INT TERM
        print_error "Could not set the old key aside. Aborting rotation; the old key is untouched."
        rm -f "$new_key" "$new_key.pub"
        return 1
    fi
    if { [[ -f "$old_pub" ]] && ! mv "$old_pub" "$backup_key.pub"; } \
            || ! mv "$new_key" "$old_key" || ! mv "$new_key.pub" "$old_pub" \
            || ! key_authenticates "$old_key" "$user@$target" "$port" "$provider"; then
        trap - HUP INT TERM
        if undo_key_swap "$old_key" "$backup_key" "$new_key"; then
            print_error "The new key could not be put in place, or stopped working there. Rotation undone; the old key is restored."
            print_warning "The new public key is still on the ${provider/ssh/server}; remove it manually if desired."
        else
            print_error "The new key could not be put in place, or stopped working there. With no old private key"
            print_error "to go back to, nothing was undone; look for the new key at $old_key or $new_key"
        fi
        return 1
    fi
    trap - HUP INT TERM
    if [[ -f "$backup_key" ]]; then
        rm -f "$backup_key"
        old_deleted=true
        print_info "Old local key deleted (new key verified)."
    fi
    rm -f "$backup_key.pub"
    chmod 600 "$old_key"; chmod 644 "$old_pub"

    # Keep the config's comment header in sync with the key's rotation date
    update_config_comment "$target"

    # Remove the old public key. For GitHub, look up its numeric id by matching
    # the stored "<type> <blob>" (GitHub keeps no comment) and delete it via the
    # API. For a regular server, filter it out of authorized_keys using the new
    # key to authenticate; only overwrite when the filtered result is non-empty.
    if [[ "$provider" == github ]]; then
        if [[ -n "$old_blob" ]]; then
            print_info "Removing the old key from your GitHub account..."
            old_id=$(gh api --paginate user/keys --jq '.[] | [.id, .key] | @tsv' 2>/dev/null \
                | awk -F'\t' -v k="$old_type $old_blob" '$2 == k { print $1; exit }') || true
            if [[ -n "$old_id" ]] && gh ssh-key delete "$old_id" --yes >/dev/null 2>&1; then
                old_removed=true
                print_success "Old key removed from GitHub (id $old_id)."
            else
                print_warning "Could not remove the old key from GitHub automatically."
                print_warning "Delete it manually at https://github.com/settings/keys"
            fi
        fi
    elif [[ -n "$old_blob" ]]; then
        print_info "Removing the old key from the server's authorized_keys..."
        result=$(ssh "${ROTATE_SSH_OPTS[@]}" -n -i "$old_key" -p "$port" -o IdentitiesOnly=yes \
                -o BatchMode=yes "$user@$target" "$(remove_key_cmd "$old_blob")") || result=""
        # Last line only: the account's shell startup files may print things too
        result="${result##*$'\n'}"
        if [[ "$result" == REMOVED ]]; then
            old_removed=true
            print_success "Old key removed from the server."
        elif [[ "$result" == @(ABSENT|NOFILE) ]]; then
            print_warning "The old key isn't in ~/.ssh/authorized_keys on the server. If the server keeps keys"
            print_warning "anywhere else, it may still be accepted. Look for this key there:"
            echo "  $old_blob"
        else
            print_warning "Could not remove the old key automatically. On the server, delete the"
            print_warning "authorized_keys line containing this key:"
            echo "  $old_blob"
        fi
    fi

    echo
    print_success "Key rotation completed!"
    print_info "Summary:"
    echo "  ✓ New $key_type key generated and installed: $old_key"
    echo "  ✓ New key verified working"
    [[ "$old_deleted" == true ]] && echo "  ✓ Old key deleted locally"
    [[ "$CONFIG_COMMENT_TAGGED" == true ]] && echo "  ✓ Config comment tagged (rotated $(date +%Y-%m-%d))"
    if [[ "$old_removed" == true ]]; then
        echo "  ✓ Old key removed from the ${provider/ssh/server}"
    else
        echo "  ! Old key NOT removed from the ${provider/ssh/server}; remove it manually"
    fi
    echo
    print_info "Connect as usual:"
    echo "  ssh $target"
    return 0
}

# Remove a public key from a server's authorized_keys — the inverse of the
# install step. Target the host by --host (or --alias, which reads
# HostName/User/Port from ~/.ssh/config); pick the key to remove with --pubkey
# <file> or --key '<literal>' (default: ~/.ssh/id_ed25519.pub). Matching is on
# the key's base64 blob, so the comment is irrelevant, and the server refuses to
# empty authorized_keys (so you can't strand yourself without any key).
do_remove_key() {
    local target hostname user port auth_key pub blob desc result
    local ssh_auth=()

    target="${ALIAS:-$HOST}"
    if [[ -z "$target" ]]; then
        print_error "Remove-key needs a target. Use --host <host> or --alias <name>."
        return 1
    fi

    # Prefer a matching config entry (for HostName/User/Port and an identity to
    # authenticate with); otherwise fall back to the --host/--user/--port flags.
    if [[ -f "$SSH_CONFIG" ]] && host_exists "$target" "$SSH_CONFIG"; then
        hostname=$(config_get "$target" HostName); hostname="${hostname:-$target}"
        user=$(config_get "$target" User);         user="${user:-$REMOTE_USER}"
        port=$(config_get "$target" Port);         port="${port:-$PORT}"
        auth_key=$(config_get "$target" IdentityFile); auth_key="${auth_key/#\~/$HOME}"
    else
        hostname="$target"; user="$REMOTE_USER"; port="$PORT"; auth_key=""
    fi

    # Resolve the key blob to remove: a literal string wins, else a .pub file.
    if [[ -n "$REMOVE_KEY_LITERAL" ]]; then
        blob=$(tr -d '\r' <<< "$REMOVE_KEY_LITERAL" | awk '{print ($2 != "" ? $2 : $1)}')
        desc="(literal key)"
    else
        pub="${REMOVE_PUBKEY:-$HOME/.ssh/id_ed25519.pub}"
        pub="${pub/#\~/$HOME}"
        if [[ ! -f "$pub" ]]; then
            print_error "Public key file not found: $pub"
            print_info "Pass --pubkey <file> or --key '<ssh-... AAAA...>'."
            return 1
        fi
        blob=$(tr -d '\r' < "$pub" | awk '{print $2}')
        desc="$pub"
    fi
    # It goes into a remote command, so accept nothing but base64
    if ! [[ "$blob" =~ ^[A-Za-z0-9+/]+=*$ ]]; then
        print_error "Could not read a key blob to remove from ${desc}."
        return 1
    fi

    # Authenticate with the entry's own key when we have one, so we're not
    # relying on (and possibly about to remove) the key being deleted.
    if [[ -n "$auth_key" && -f "$auth_key" ]]; then
        ssh_auth=(-i "$auth_key" -o IdentitiesOnly=yes)
    fi

    print_info "Removing key from $user@$hostname:$port"
    echo "  Key: $desc"

    # -n keeps ssh off our stdin (safe if ever called in a loop); no BatchMode,
    # so a passphrase/password prompt can still appear for the auth key.
    if ! result=$(ssh "${ROTATE_SSH_OPTS[@]}" -n "${ssh_auth[@]}" -p "$port" \
            -o ConnectTimeout=10 "$user@$hostname" "$(remove_key_cmd "$blob")"); then
        print_error "Could not connect to $user@$hostname:$port to remove the key."
        return 1
    fi

    # Last line only: the account's shell startup files may print things too
    case "${result##*$'\n'}" in
        REMOVED) print_success "Key removed from $user@$hostname." ;;
        ABSENT)  print_info "That key isn't in authorized_keys on $user@$hostname — nothing to do." ;;
        NOFILE)  print_info "No authorized_keys file on $user@$hostname — nothing to do." ;;
        ONLYKEY) print_warning "That key is the ONLY authorized key on $user@$hostname — refused (removing it would lock you out)."
                 print_warning "Add another key first, or remove it by hand if you're sure."
                 return 1 ;;
        FAILED)  print_error "Could not update authorized_keys on $user@$hostname (disk full, or no write access?)."
                 return 1 ;;
        *)       print_warning "Unexpected response from $user@$hostname: ${result:-<empty>}"; return 1 ;;
    esac
    return 0
}

# ---------------------------------------------------------------------------
# Bootstrap mode: set up ANOTHER machine's key access to servers that THIS
# machine can already reach. Solves the chicken-and-egg problem of a brand new
# machine and a fleet with "PasswordAuthentication no": there is no way in to
# run ssh-copy-id from, so the key has to be placed using an existing machine's
# working access. The private key is generated on the new machine and never
# leaves it — only the .pub travels.
# ---------------------------------------------------------------------------

# Names that get interpolated into the remote shell snippets below are limited
# to characters with no meaning to a shell, so nothing needs quoting on the far
# side and a stray hosts-file line can't smuggle in a command.
valid_name() {
    [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]]
}

# Split a target spec "[user@]host[:port]" into SPEC_USER/SPEC_NAME/SPEC_PORT,
# appending --domain to a bare (dotless) name. Used both per host and up front,
# so the alias a batch will derive is known before anything is touched.
SPEC_USER=""
SPEC_NAME=""
SPEC_PORT=""
parse_target_spec() {
    local s="$1"
    SPEC_USER=""
    SPEC_PORT=""
    if [[ "$s" == *@* ]]; then SPEC_USER="${s%%@*}"; s="${s#*@}"; fi
    if [[ "$s" == *:* ]]; then SPEC_PORT="${s##*:}"; s="${s%:*}"; fi
    if [[ -n "$DOMAIN" && "$s" != *.* ]]; then s="$s.$DOMAIN"; fi
    SPEC_NAME="$s"
}

# Ask ssh itself what it would use for a name, into CFG_USER/CFG_HOSTNAME/
# CFG_PORT. "ssh -G" applies the whole config the way a real connection would —
# including wildcard patterns ("Host *.example.com") and Match blocks, which an
# exact-alias lookup misses, and which is exactly how fleets tend to be
# configured. For a name with no config at all it just echoes back the defaults.
CFG_USER=""
CFG_HOSTNAME=""
CFG_PORT=""
CFG_PROXYJUMP=""
CFG_PROXYCOMMAND=""
resolve_ssh_config() {
    local g
    CFG_USER=""; CFG_HOSTNAME=""; CFG_PORT=""; CFG_PROXYJUMP=""; CFG_PROXYCOMMAND=""
    g=$(ssh -G "$1" 2>/dev/null) || return 1
    CFG_USER=$(awk 'tolower($1) == "user" { print $2; exit }' <<< "$g")
    CFG_HOSTNAME=$(awk 'tolower($1) == "hostname" { print $2; exit }' <<< "$g")
    CFG_PORT=$(awk 'tolower($1) == "port" { print $2; exit }' <<< "$g")
    # Only printed when actually set, so a value here means the connection goes
    # through a proxy — which the machine we're bootstrapping has to reproduce.
    CFG_PROXYJUMP=$(awk 'tolower($1) == "proxyjump" { $1 = ""; sub(/^[[:space:]]+/, ""); print; exit }' <<< "$g")
    CFG_PROXYCOMMAND=$(awk 'tolower($1) == "proxycommand" { $1 = ""; sub(/^[[:space:]]+/, ""); print; exit }' <<< "$g")
    [[ -n "$CFG_HOSTNAME" ]]
}

# Generate the key on the new machine if it isn't already there (re-running the
# batch reuses it), then print "GENERATED"/"REUSED" and the public key.
# Expects: keyfile, keytype, keybits, target_host, today.
read -r -d '' REMOTE_GEN_SH <<'REMOTE_GEN_EOF' || true
set -e
umask 077
mkdir -p "$HOME/.ssh"
chmod 700 "$HOME/.ssh"
k="$HOME/.ssh/$keyfile"
if [ -f "$k" ]; then
    status=REUSED
else
    c="$(id -un)@$(hostname 2>/dev/null || uname -n)_to_${target_host} (created ${today})"
    if [ "$keytype" = ed25519 ]; then
        ssh-keygen -t ed25519 -N '' -C "$c" -f "$k" >/dev/null
    else
        ssh-keygen -t "$keytype" -b "$keybits" -N '' -C "$c" -f "$k" >/dev/null
    fi
    status=GENERATED
fi
[ -f "$k.pub" ] || ssh-keygen -y -f "$k" > "$k.pub"
chmod 600 "$k"
chmod 644 "$k.pub"
printf '%s\n' "$status"
cat "$k.pub"
REMOTE_GEN_EOF

# Append the public key (read from stdin) to the target server's
# authorized_keys, unless the same key material is already there. Matching is on
# the base64 blob, not the whole line, so a re-run with a different comment
# doesn't add a duplicate.
read -r -d '' REMOTE_ADD_KEY_SH <<'REMOTE_ADD_EOF' || true
set -e
umask 077
newkey=$(cat)
blob=$(printf '%s\n' "$newkey" | awk '{print $2}')
if [ -z "$blob" ]; then printf 'BADKEY\n'; exit 0; fi
mkdir -p "$HOME/.ssh"
chmod 700 "$HOME/.ssh"
f="$HOME/.ssh/authorized_keys"
[ -f "$f" ] || : > "$f"
if awk -v b="$blob" '{ for (i = 1; i <= NF; i++) if ($i == b) found = 1 } END { exit found ? 0 : 1 }' "$f"; then
    chmod 600 "$f"
    printf 'PRESENT\n'
else
    # Don't glue the key onto a last line that lacks its newline.
    [ -z "$(tail -c 1 "$f")" ] || echo >> "$f"
    printf '%s\n' "$newkey" >> "$f"
    chmod 600 "$f"
    printf 'ADDED\n'
fi
REMOTE_ADD_EOF

# Write the Host entry (read from stdin) into the new machine's ~/.ssh/config:
# drop any existing block for the same alias, then insert above the first
# "Host *" catch-all — the same first-match-wins ordering the local path uses.
# Expects: alias_name, do_backup.
read -r -d '' REMOTE_CONFIG_SH <<'REMOTE_CONFIG_EOF' || true
set -e
umask 077
entry=$(cat)
cfg="$HOME/.ssh/config"
mkdir -p "$HOME/.ssh"
chmod 700 "$HOME/.ssh"
# ~/.ssh/config is often a symlink into a dotfiles repo. Resolve it and write
# THROUGH the link (cat >), so the link isn't replaced by a regular file and the
# dotfiles copy left orphaned.
real="$cfg"
if [ -L "$cfg" ]; then
    real=$(readlink -f "$cfg" 2>/dev/null) || real="$cfg"
    [ -n "$real" ] || real="$cfg"
fi
[ -f "$real" ] || : > "$real"
if [ "$do_backup" = 1 ] && [ -s "$real" ]; then
    cp "$real" "$real.backup.$(date +%Y%m%d_%H%M%S)"
fi
t1=$(mktemp)
t2=$(mktemp)
awk -v host="$alias_name" '
    function host_line_matches(host,   i) {
        for (i = 2; i <= NF; i++) if ($i == host) return 1
        return 0
    }
    function flush() { printf "%s", buf; buf = "" }
    # A Host/Match line is the only thing that ends a block: an ssh_config block
    # runs to the next one, blank lines and comments included.
    /^[[:space:]]*[Hh]ost[[:space:]]/ {
        skip = 0
        if (host_line_matches(host)) {
            # A grouped "Host a b" line still serves its other aliases, so drop
            # only ours from it and keep the block; removing the whole thing
            # would silently take those siblings with it.
            rest = ""
            for (i = 2; i <= NF; i++) if ($i != host) rest = rest " " $i
            if (rest != "") { flush(); print $1 rest; next }
            skip = 1; buf = ""; next
        }
        flush(); print; next
    }
    /^[[:space:]]*[Mm]atch[[:space:]]/ { skip = 0; flush(); print; next }
    # Comments and blank lines are buffered rather than emitted: a run of them
    # directly above a block heads THAT block, so it has to survive even when it
    # sits inside the one being removed. A directive line proves the run was
    # interior to the removed block, so it is dropped there.
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { buf = buf $0 "\n"; next }
    { if (skip) { buf = ""; next } flush(); print }
    END { if (!skip) flush() }
' "$real" > "$t1"
ENTRY="$entry" awk '
    function is_catchall(   i) { for (i = 2; i <= NF; i++) if ($i == "*") return 1; return 0 }
    { lines[NR] = $0 }
    !done && /^[[:space:]]*[Hh]ost[[:space:]]/ && is_catchall() {
        insat = (runstart > 0 ? runstart : NR); done = 1
    }
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { if (runstart == 0) runstart = NR; next }
    { runstart = 0 }
    END {
        for (k = 1; k <= NR; k++) {
            if (done && k == insat) print ENVIRON["ENTRY"]
            print lines[k]
        }
        if (!done) print ENVIRON["ENTRY"]
    }
' "$t1" > "$t2"
cat "$t2" > "$real"
chmod 600 "$real"
rm -f "$t1" "$t2"
printf 'WROTE\n'
REMOTE_CONFIG_EOF

# Connections to the machine being bootstrapped go over a control socket THIS
# run creates in a private temp dir: one authentication for the whole batch (the
# machine may only be reachable by password yet), with no risk of riding a
# pre-existing master socket that points somewhere else.
BOOTSTRAP_CTL_DIR=""
bootstrap_cleanup() {
    [[ -n "$BOOTSTRAP_CTL_DIR" ]] || return 0
    ssh -o ControlPath="$BOOTSTRAP_CTL_DIR/ctl" -O exit "$BOOTSTRAP" >/dev/null 2>&1 || true
    rm -rf "$BOOTSTRAP_CTL_DIR"
    BOOTSTRAP_CTL_DIR=""
}

machine_ssh() {
    ssh -o ControlMaster=auto -o ControlPath="$BOOTSTRAP_CTL_DIR/ctl" -o ControlPersist=60 \
        -o ConnectTimeout=15 "$BOOTSTRAP" "$@"
}

# Bootstrap one server. Every failure is local to this host: it returns non-zero
# and the batch carries on with the next one.
BOOTSTRAP_CONFIG_BACKED_UP=false
BOOTSTRAP_FAIL_REASON=""
bootstrap_one() {
    local spec="$1"
    local name user port hostname alias key_prefix key_base pub comment
    local out status entry do_backup

    BOOTSTRAP_FAIL_REASON=""

    parse_target_spec "$spec"
    name="$SPEC_NAME"
    user="$SPEC_USER"
    port="$SPEC_PORT"

    if ! valid_name "$name"; then
        BOOTSTRAP_FAIL_REASON="invalid host name '$name'"
        return 1
    fi
    if [[ -n "$user" ]] && ! valid_name "$user"; then
        BOOTSTRAP_FAIL_REASON="invalid user name '$user'"
        return 1
    fi
    if [[ -n "$port" ]] && ! [[ "$port" =~ ^[0-9]+$ ]]; then
        BOOTSTRAP_FAIL_REASON="invalid port '$port'"
        return 1
    fi

    # Take the settings this machine already uses for the server — they are what
    # the new machine needs in its own config, and they let ssh authenticate here
    # with the identity that already works. Explicit values win over the config:
    # a spec's user@/:port first, then --user/--port, then what ssh resolves.
    if resolve_ssh_config "$name"; then
        hostname="$CFG_HOSTNAME"
        if [[ -z "$user" ]]; then
            [[ "$REMOTE_USER_SET" == true ]] && user="$REMOTE_USER" || user="$CFG_USER"
        fi
        if [[ -z "$port" ]]; then
            [[ "$PORT_SET" == true ]] && port="$PORT" || port="$CFG_PORT"
        fi
    else
        hostname="$name"
    fi
    user="${user:-$REMOTE_USER}"
    port="${port:-$PORT}"
    if ! valid_name "$hostname"; then
        BOOTSTRAP_FAIL_REASON="invalid HostName '$hostname'"
        return 1
    fi

    # Connect by NAME so any config for it (identity, ProxyJump, wildcard block)
    # still applies, but pin the user and port to what we resolved — otherwise a
    # spec like "otheruser@server:2222" would install the key into the account
    # the config names while the entry we write points somewhere else.
    local ssh_target=(-l "$user" -p "$port" "$name")

    # A ProxyCommand is a command line for THIS machine — the other one may not
    # have the binary, the socket or the credentials it needs, and we'd only find
    # out after the key was already installed. Refuse before touching the server.
    if [[ -n "$CFG_PROXYCOMMAND" ]]; then
        BOOTSTRAP_FAIL_REASON="reached through a ProxyCommand, which can't be reproduced on $BOOTSTRAP — set that host up by hand"
        return 1
    fi

    # One alias per server on the new machine: --alias when a single --host was
    # given, otherwise the short name (first label) of the server.
    alias="$ALIAS"
    [[ -n "$alias" ]] || alias="${name%%.*}"
    if ! valid_name "$alias"; then
        BOOTSTRAP_FAIL_REASON="invalid alias '$alias'"
        return 1
    fi

    case "$KEY_TYPE" in
        ed25519) key_prefix="id_ed25519" ;;
        rsa)     key_prefix="id_rsa" ;;
        ecdsa)   key_prefix="id_ecdsa" ;;
    esac
    key_base="${key_prefix}_${KEY_NAME:-$alias}"
    if ! valid_name "$key_base"; then
        BOOTSTRAP_FAIL_REASON="invalid key name '${KEY_NAME:-$alias}'"
        return 1
    fi

    print_info "Bootstrapping $BOOTSTRAP -> $user@$hostname:$port (alias '$alias')"

    # Confirm the server we're about to add a key to is the host we think it is,
    # before anything is generated or written.
    if ! verify_host_identity "$hostname" "$port"; then
        BOOTSTRAP_FAIL_REASON="host identity not confirmed"
        return 1
    fi

    # 1. Generate the key ON the new machine. The private key never moves.
    if ! out=$(machine_ssh "keyfile=$key_base keytype=$KEY_TYPE keybits=$KEY_BITS target_host=$name today=$(date +%Y-%m-%d)
$REMOTE_GEN_SH" </dev/null); then
        BOOTSTRAP_FAIL_REASON="could not generate the key on $BOOTSTRAP"
        return 1
    fi
    status=$(head -n1 <<< "$out")
    pub=$(sed -n '2p' <<< "$out")
    if [[ -z "$pub" || "$pub" != ssh-* && "$pub" != ecdsa-* && "$pub" != sk-* ]]; then
        BOOTSTRAP_FAIL_REASON="no public key returned from $BOOTSTRAP"
        return 1
    fi
    case "$status" in
        GENERATED) print_success "  Key generated on $BOOTSTRAP: ~/.ssh/$key_base" ;;
        *)         print_info "  Reusing existing key on $BOOTSTRAP: ~/.ssh/$key_base" ;;
    esac

    # 2. Install the public key on the server, using THIS machine's access.
    if ! out=$(ssh "${SSH_NOMUX[@]}" -o ConnectTimeout=15 "${ssh_target[@]}" \
            "$REMOTE_ADD_KEY_SH" <<< "$pub"); then
        BOOTSTRAP_FAIL_REASON="could not reach $user@$hostname:$port from here"
        return 1
    fi
    case "$out" in
        ADDED)   print_success "  Public key added to $user@$hostname:$port" ;;
        PRESENT) print_info "  Public key already in authorized_keys on $user@$hostname:$port" ;;
        *)       BOOTSTRAP_FAIL_REASON="unexpected response installing the key: ${out:-<empty>}"
                 return 1 ;;
    esac

    # 3. Write the Host entry on the new machine (~ is expanded by ssh there, so
    #    we don't need to know its home directory).
    comment=$(cut -d' ' -f3- <<< "$pub")
    entry="
# ${comment:-$alias}
Host $alias
    HostName $hostname
    User $user
    Port $port"
    # This machine only reaches the server through a jump host, so the entry is
    # useless without it. Carry it over — but the new machine needs its own
    # access to that jump host, which is a separate bootstrap.
    if [[ -n "$CFG_PROXYJUMP" ]]; then
        entry="$entry
    ProxyJump $CFG_PROXYJUMP"
        print_warning "  This server is reached via ProxyJump $CFG_PROXYJUMP — $BOOTSTRAP needs its own access to that jump host."
    fi
    entry="$entry
    IdentityFile ~/.ssh/$key_base
    IdentitiesOnly yes
"
    do_backup=0
    [[ "$BOOTSTRAP_CONFIG_BACKED_UP" == false ]] && do_backup=1
    if ! out=$(machine_ssh "alias_name=$alias do_backup=$do_backup
$REMOTE_CONFIG_SH" <<< "$entry") || [[ "$out" != WROTE ]]; then
        BOOTSTRAP_FAIL_REASON="key installed, but the SSH config entry on $BOOTSTRAP failed"
        return 1
    fi
    BOOTSTRAP_CONFIG_BACKED_UP=true
    print_success "  SSH config entry '$alias' written on $BOOTSTRAP"

    # 4. Verify the way the user will actually connect: "ssh <alias>" ON the new
    #    machine. A bare "-i key user@host" probe would bypass the entry we just
    #    wrote — an earlier Host/Match rule there can shadow it (first-match-wins)
    #    and send the alias to another account or host, which the probe would
    #    never notice. ControlPath=none stops an already-open multiplexed session
    #    from making a broken key look fine, and the entry's own IdentitiesOnly
    #    keeps some other key from being what actually authenticates.
    out=$(machine_ssh "ssh -o ControlPath=none -o BatchMode=yes \
            -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 \
            $alias 'id -un'" </dev/null 2>/dev/null) || out=""
    out="${out//[$'\r\n']/}"
    if [[ -z "$out" ]]; then
        BOOTSTRAP_FAIL_REASON="'ssh $alias' on $BOOTSTRAP could not connect to $user@$hostname:$port with the new key"
        return 1
    fi
    if [[ "$out" != "$user" ]]; then
        BOOTSTRAP_FAIL_REASON="'ssh $alias' on $BOOTSTRAP lands on account '$out', not '$user' — an earlier Host/Match rule there is shadowing the new entry"
        return 1
    fi
    print_success "  Verified: $BOOTSTRAP can now 'ssh $alias'"
    return 0
}

# Drive the bootstrap over one or many servers, failing per host rather than
# per run, and print a summary at the end.
do_bootstrap() {
    local targets=() line spec ok=() failed=()
    local name reason

    case "$KEY_TYPE" in
        ed25519|rsa) ;;
        # --bits defaults to an RSA size; ECDSA only accepts 256/384/521, so an
        # untouched default would fail on the far side. Match the setup path's 521.
        ecdsa) [[ "$KEY_BITS" == 4096 ]] && KEY_BITS=521 ;;
        *) print_error "Invalid key type: $KEY_TYPE. Supported types: ed25519, rsa, ecdsa"
           return 1 ;;
    esac

    if [[ -n "$HOSTS_FILE" ]]; then
        if [[ ! -f "$HOSTS_FILE" ]]; then
            print_error "Hosts file not found: $HOSTS_FILE"
            return 1
        fi
        # Read the whole list up front so stdin stays the terminal — the host
        # identity check below may need to ask a question.
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="${line%%#*}"
            line="${line#"${line%%[![:space:]]*}"}"
            line="${line%"${line##*[![:space:]]}"}"
            [[ -n "$line" ]] && targets+=("$line")
        done < "$HOSTS_FILE"
    fi
    [[ -n "$HOST" ]] && targets+=("$HOST")

    if (( ${#targets[@]} == 0 )); then
        print_error "Bootstrap needs at least one server. Use --host <server> or --hosts-file <file>."
        return 1
    fi
    if [[ -n "$ALIAS" && ${#targets[@]} -gt 1 ]]; then
        print_error "--alias applies to a single server; with multiple servers the alias is derived from each name."
        return 1
    fi
    if [[ -n "$KEY_NAME" && ${#targets[@]} -gt 1 ]]; then
        print_error "--name applies to a single server; with multiple servers the key name is derived from each alias."
        return 1
    fi

    # Derived aliases have to be unique. "web.prod.example.com" and
    # "web.staging.example.com" both shorten to "web", which would share one key
    # and overwrite each other's config entry while the summary claimed both
    # succeeded — catch it before anything is written.
    if [[ -z "$ALIAS" && ${#targets[@]} -gt 1 ]]; then
        local dupes
        dupes=$(for spec in "${targets[@]}"; do
                    parse_target_spec "$spec"; printf '%s\n' "${SPEC_NAME%%.*}"
                done | sort | uniq -d)
        if [[ -n "$dupes" ]]; then
            print_error "These servers shorten to the same alias, so they'd overwrite each other:"
            while IFS= read -r line; do echo "    $line"; done <<< "$dupes"
            print_info "Bootstrap them one at a time with --host <server> --alias <unique-name>."
            return 1
        fi
    fi

    print_info "Bootstrapping SSH access for '$BOOTSTRAP' to ${#targets[@]} server(s)."
    echo "  Keys are generated on '$BOOTSTRAP' — no private key is ever copied."
    echo

    # Confirm the machine we're about to run commands on is the one we mean,
    # BEFORE any remote code runs. If the name resolved to the wrong box (or a
    # spoofed one), it would otherwise hand us a public key that we'd then go
    # and install on every server in the batch.
    local m_host m_port
    if resolve_ssh_config "$BOOTSTRAP"; then
        m_host="$CFG_HOSTNAME"; m_port="${CFG_PORT:-22}"
    else
        m_host="$BOOTSTRAP"; m_port=22
    fi
    if ! verify_host_identity "$m_host" "$m_port"; then
        print_error "Aborting: the identity of '$BOOTSTRAP' could not be confirmed."
        return 1
    fi

    BOOTSTRAP_CTL_DIR=$(mktemp -d)
    trap bootstrap_cleanup EXIT
    trap 'bootstrap_cleanup; exit 130' INT
    trap 'bootstrap_cleanup; exit 143' TERM

    # One connection up front: it opens the shared control socket (so a password
    # prompt happens at most once) and proves the machine has everything the
    # later steps need — including the ssh CLIENT, which the final verification
    # runs. Checking it here means a machine with sshd but no client can't get
    # halfway through and leave a key installed on servers it can't use.
    if ! machine_ssh 'command -v ssh >/dev/null && command -v ssh-keygen >/dev/null &&
            command -v awk >/dev/null && command -v mktemp >/dev/null' </dev/null; then
        print_error "Cannot reach '$BOOTSTRAP', or it lacks ssh/ssh-keygen/awk/mktemp."
        print_info "The machine being bootstrapped must be reachable from here (password auth is fine)."
        return 1
    fi

    for spec in "${targets[@]}"; do
        if bootstrap_one "$spec"; then
            ok+=("$spec")
        else
            print_error "  Failed: ${BOOTSTRAP_FAIL_REASON:-unknown error}"
            failed+=("$spec	${BOOTSTRAP_FAIL_REASON:-unknown error}")
        fi
        echo
    done

    print_info "Bootstrap summary for '$BOOTSTRAP':"
    for spec in ${ok[@]+"${ok[@]}"}; do
        echo -e "  ${GREEN}ok${NC}      $spec"
    done
    for spec in ${failed[@]+"${failed[@]}"}; do
        IFS=$'\t' read -r name reason <<< "$spec"
        echo -e "  ${RED}failed${NC}  $name — $reason"
    done
    echo
    if (( ${#failed[@]} == 0 )); then
        print_success "${#ok[@]} of ${#targets[@]} server(s) bootstrapped."
    else
        print_warning "${#ok[@]} of ${#targets[@]} server(s) bootstrapped; ${#failed[@]} failed."
    fi

    if (( ${#ok[@]} > 0 )); then
        echo
        print_info "'$BOOTSTRAP' now has its own key on each server above. If you had put a"
        print_info "shared key on them to get this far, it is now redundant — remove it with:"
        echo "  ssh-setup --remove-key --host <server> --pubkey ~/.ssh/<shared-key>.pub"
    fi

    (( ${#failed[@]} == 0 ))
}

# Preflight the target's SSH host identity BEFORE generating or copying a key.
# The script's connections inherit the user's "Host *" settings, which may
# include "StrictHostKeyChecking no" — so a name that has silently resolved to
# the WRONG host (e.g. a DNS wildcard fall-through when its real record is
# momentarily missing) would be trusted and handed our key. This catches that:
# a CHANGED host key aborts, an UNKNOWN host key shows the fingerprint + resolved
# IP and asks, and a host key that matches known_hosts proceeds quietly.
verify_host_identity() {
    local host="$1" port="$2" scan ips known_pairs scan_pairs changed=0 ktype kblob sblob reply
    local known_target="$host"

    # OpenSSH files a host reached on a non-default port under "[host]:port", so
    # a bare-name lookup for one of those finds nothing and a CHANGED key would
    # read as a merely unknown host — which is a prompt, not a refusal.
    [[ "$port" != 22 ]] && known_target="[$host]:$port"

    ips=$(getent hosts "$host" 2>/dev/null | awk '{print $1}' | sort -u | paste -sd', ' -)

    # A raw protocol handshake (no auth, no ControlMaster) to read the host key.
    scan=$(ssh-keyscan -T 7 -p "$port" "$host" 2>/dev/null)
    if [[ -z "$scan" ]]; then
        print_warning "Couldn't read $host's host key (host down or filtered) — skipping identity check."
        return 0
    fi
    scan_pairs=$(awk '!/^#/ && NF>=3 { print $(NF-1), $NF }' <<< "$scan")

    if ! known_pairs=$(ssh-keygen -F "$known_target" 2>/dev/null | awk '!/^#/ && NF>=3 { print $(NF-1), $NF }') \
            || [[ -z "$known_pairs" ]]; then
        # UNKNOWN host: normal for a genuine first-time setup, but also exactly what
        # a fall-through to a brand-new wrong host looks like — surface and confirm.
        print_warning "The host key for '$host' is not yet in known_hosts."
        [[ -n "$ips" ]] && echo "  Resolves to: $ips"
        echo "  Presented host key(s):"
        printf '%s\n' "$scan" | ssh-keygen -lf - 2>/dev/null | sed 's/^/    /'
        echo "  Make sure this is the host you expect — a bare name can resolve to a"
        echo "  wildcard/ingress box if its real DNS record is momentarily missing."
        read -rp "  Trust this host and continue? (y/N): " -n 1 reply || reply=""
        echo
        if [[ ! "$reply" =~ ^[Yy]$ ]]; then
            print_error "Aborted: host identity not confirmed for '$host'."
            return 1
        fi
        return 0
    fi

    # Known host: detect a CHANGED key the way ssh does — a key type present in
    # both known_hosts and the server's current offer whose material differs.
    while read -r ktype kblob; do
        [[ -z "$ktype" ]] && continue
        sblob=$(awk -v t="$ktype" '$1 == t { print $2; exit }' <<< "$scan_pairs")
        [[ -n "$sblob" && "$sblob" != "$kblob" ]] && changed=1
    done <<< "$known_pairs"

    if (( changed )); then
        print_error "Host key for '$host' does NOT match ~/.ssh/known_hosts — refusing to continue."
        [[ -n "$ips" ]] && echo "  '$host' currently resolves to: $ips"
        echo "  Now presented:"
        printf '%s\n' "$scan" | ssh-keygen -lf - 2>/dev/null | sed 's/^/    /'
        echo "  Previously trusted:"
        ssh-keygen -lF "$known_target" 2>/dev/null | grep -v '^#' | sed 's/^/    /'
        echo
        print_warning "This usually means one of:"
        echo "    - the name resolved to a DIFFERENT host (e.g. DNS wildcard fall-through)"
        echo "    - the server was legitimately reinstalled (new host key)"
        echo "  Check where it points first:  getent hosts $host"
        echo "  If the change is expected, clear the old key and retry:  ssh-keygen -R '$known_target'"
        return 1
    fi

    print_info "Host key for '$host' verified against known_hosts."
    return 0
}

# Default values (REMOTE_USER defaults to the local user once resolved below)
REMOTE_USER=""
REMOTE_USER_SET=false
PORT=22
PORT_SET=false
KEY_TYPE="ed25519"
KEY_BITS=4096
HOST=""
KEY_NAME=""
COMMENT=""
ALIAS=""
ROTATE=false
CHECK_AGE=false
MAX_AGE_DAYS=90
LOCAL_USER=""
REMOVE_KEY=false
REMOVE_PUBKEY=""
REMOVE_KEY_LITERAL=""
BOOTSTRAP=""
HOSTS_FILE=""
DOMAIN=""

# Keep the original arguments so we can re-exec as the target user unchanged
# (minus --local-user) when installing on someone else's behalf.
ORIG_ARGS=("$@")

# Parse command line arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        -h|--host)
            HOST="$2"
            shift 2
            ;;
        -u|--user)
            REMOTE_USER="$2"
            REMOTE_USER_SET=true
            shift 2
            ;;
        -p|--port)
            PORT="$2"
            PORT_SET=true
            shift 2
            ;;
        -n|--name)
            KEY_NAME="$2"
            shift 2
            ;;
        -c|--comment)
            COMMENT="$2"
            shift 2
            ;;
        -t|--type)
            KEY_TYPE="$2"
            shift 2
            ;;
        -b|--bits)
            KEY_BITS="$2"
            shift 2
            ;;
        --alias)
            ALIAS="$2"
            shift 2
            ;;
        --local-user)
            LOCAL_USER="$2"
            shift 2
            ;;
        --rotate)
            ROTATE=true
            shift
            ;;
        --check-age)
            CHECK_AGE=true
            shift
            ;;
        --remove-key)
            REMOVE_KEY=true
            shift
            ;;
        --pubkey)
            if [[ $# -lt 2 ]]; then
                print_error "--pubkey requires a path to a .pub file."
                exit 1
            fi
            REMOVE_PUBKEY="$2"
            shift 2
            ;;
        --key)
            if [[ $# -lt 2 ]]; then
                print_error "--key requires a public key string (e.g. 'ssh-ed25519 AAAA...')."
                exit 1
            fi
            REMOVE_KEY_LITERAL="$2"
            shift 2
            ;;
        --bootstrap)
            if [[ $# -lt 2 ]]; then
                print_error "--bootstrap requires the machine to set up (e.g. --bootstrap newbox)."
                exit 1
            fi
            BOOTSTRAP="$2"
            shift 2
            ;;
        --hosts-file)
            if [[ $# -lt 2 ]]; then
                print_error "--hosts-file requires a path to a file listing servers."
                exit 1
            fi
            HOSTS_FILE="$2"
            shift 2
            ;;
        --domain)
            if [[ $# -lt 2 ]]; then
                print_error "--domain requires a domain suffix (e.g. --domain example.com)."
                exit 1
            fi
            DOMAIN="${2#.}"
            shift 2
            ;;
        --max-age)
            if [[ $# -lt 2 ]]; then
                print_error "--max-age requires a value (number of days)."
                exit 1
            fi
            MAX_AGE_DAYS="$2"
            shift 2
            ;;
        --help)
            usage
            exit 0
            ;;
        *)
            print_error "Unknown option: $1"
            usage
            exit 1
            ;;
    esac
done

CURRENT_USER=$(id -un)
LOCAL_USER="${LOCAL_USER:-$CURRENT_USER}"

# Installing for a different local account: re-exec the whole script as that
# user. From there ssh natively resolves their ~/.ssh/config, known_hosts,
# identities and agent, and every file created is already owned by them — no
# chown dance and no config/known_hosts path juggling. Requires root.
if [[ "$LOCAL_USER" != "$CURRENT_USER" ]]; then
    if [[ $EUID -ne 0 ]]; then
        print_error "Installing for another user ($LOCAL_USER) requires running as root."
        exit 1
    fi
    if ! id "$LOCAL_USER" >/dev/null 2>&1; then
        print_error "No such local user: '$LOCAL_USER'"
        exit 1
    fi
    if ! command -v runuser >/dev/null 2>&1; then
        print_error "runuser (util-linux) is required to install for another user but was not found."
        exit 1
    fi

    # Forward the original args, dropping --local-user and its value.
    FORWARD_ARGS=()
    skip_next=false
    for a in "${ORIG_ARGS[@]}"; do
        if [[ "$skip_next" == true ]]; then skip_next=false; continue; fi
        if [[ "$a" == "--local-user" ]]; then skip_next=true; continue; fi
        FORWARD_ARGS+=("$a")
    done

    # Resolve to an absolute path: $0 is already absolute when run via PATH or a
    # shebang; make it absolute for ./script or bare relative invocations too.
    SELF="$0"
    [[ "$SELF" == /* ]] || SELF="$(pwd)/$SELF"

    print_info "Setting up SSH for '$LOCAL_USER' — re-running as that user..."
    exec runuser -u "$LOCAL_USER" -- bash "$SELF" "${FORWARD_ARGS[@]}"
fi

# From here on we are running as the account the key/config are installed for,
# so plain $HOME is that account's home — exactly where ssh will look later.
SSH_DIR="$HOME/.ssh"
SSH_CONFIG="$SSH_DIR/config"

# The remote username defaults to the local account. An explicitly-empty
# --user "" is a misconfiguration (e.g. an unset automation variable), so fail
# loudly instead of silently substituting a default.
if [[ "$REMOTE_USER_SET" == true && -z "$REMOTE_USER" ]]; then
    print_error "The --user value is empty. Provide a username, or omit --user to default to '$CURRENT_USER'."
    exit 1
fi
REMOTE_USER="${REMOTE_USER:-$CURRENT_USER}"

# Bootstrap mode: set up a DIFFERENT machine's access to one or more servers,
# using this machine's existing access, then exit.
if [[ -n "$BOOTSTRAP" ]]; then
    if [[ "$ROTATE" == true || "$CHECK_AGE" == true || "$REMOVE_KEY" == true ]]; then
        print_error "--bootstrap cannot be combined with --rotate, --check-age or --remove-key."
        exit 1
    fi
    do_bootstrap
    exit $?
fi

# Age-check mode: report key ages and offer rotations, then exit.
if [[ "$CHECK_AGE" == true ]]; then
    if ! [[ "$MAX_AGE_DAYS" =~ ^[0-9]+$ ]] || (( MAX_AGE_DAYS == 0 )); then
        print_error "--max-age must be a positive number of days (got '$MAX_AGE_DAYS')."
        exit 1
    fi
    do_check_age
    exit $?
fi

# Rotation mode: replace the key of an existing entry in place (reusing its
# HostName/User/Port/IdentityFile from ~/.ssh/config), then exit.
if [[ "$ROTATE" == true ]]; then
    do_rotate
    exit $?
fi

# Remove-key mode: delete a public key from a server's authorized_keys, then exit.
if [[ "$REMOVE_KEY" == true ]]; then
    do_remove_key
    exit $?
fi

# Validate required parameters
if [[ -z "$HOST" ]]; then
    print_error "Host is required. Use -h or --host to specify the target hostname."
    usage
    exit 1
fi

# Set defaults based on host if not provided
if [[ -z "$KEY_NAME" ]]; then
    KEY_NAME="$HOST"
fi

if [[ -z "$COMMENT" ]]; then
    # Try different methods to get hostname
    if command -v hostname >/dev/null 2>&1; then
        LOCAL_HOST=$(hostname)
    elif [[ -f /etc/hostname ]]; then
        LOCAL_HOST=$(cat /etc/hostname)
    elif command -v uname >/dev/null 2>&1; then
        LOCAL_HOST=$(uname -n)
    else
        LOCAL_HOST="localhost"
    fi
    COMMENT="${CURRENT_USER}@${LOCAL_HOST}_to_${HOST}"
fi

# Tag the comment with the creation date so --check-age can compute key age
# later without any external state.
if ! grep -qE "$DATE_TAG_RE" <<< "$COMMENT"; then
    COMMENT="$COMMENT (created $(date +%Y-%m-%d))"
fi

if [[ -z "$ALIAS" ]]; then
    ALIAS="$HOST"
fi

# Validate key type
case $KEY_TYPE in
    ed25519|rsa|ecdsa)
        ;;
    *)
        print_error "Invalid key type: $KEY_TYPE. Supported types: ed25519, rsa, ecdsa"
        exit 1
        ;;
esac

# Set key filename based on type and name
if [[ "$KEY_TYPE" == "ed25519" ]]; then
    KEY_FILE="$SSH_DIR/id_ed25519_$KEY_NAME"
elif [[ "$KEY_TYPE" == "rsa" ]]; then
    KEY_FILE="$SSH_DIR/id_rsa_$KEY_NAME"
else
    KEY_FILE="$SSH_DIR/id_ecdsa_$KEY_NAME"
fi

# Display configuration
print_info "SSH Key Generation Configuration:"
echo "  Host: $HOST"
echo "  User: $REMOTE_USER"
echo "  Port: $PORT"
echo "  Key Type: $KEY_TYPE"
echo "  Key Name: $KEY_NAME"
echo "  Key File: $KEY_FILE"
echo "  Comment: $COMMENT"
echo "  SSH Config Alias: $ALIAS"
echo

# Confirm we're about to hand our key to the host we think we are — catching a
# DNS fall-through or a changed host key before anything is generated or copied.
if ! verify_host_identity "$HOST" "$PORT"; then
    exit 1
fi

# Check if key already exists
if [[ -f "$KEY_FILE" ]]; then
    print_warning "Key file $KEY_FILE already exists."
    read -p "Do you want to overwrite it? (y/N): " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        print_info "Exiting without generating new key."
        exit 0
    fi
    rm -f "$KEY_FILE" "$KEY_FILE.pub"
fi

# Create .ssh directory if it doesn't exist. mkdir/chmod are idempotent, so no
# guard is needed; running as the target user keeps ownership correct.
mkdir -p "$SSH_DIR"
chmod 700 "$SSH_DIR"

# Generate SSH key
print_info "Generating $KEY_TYPE SSH key..."
if [[ "$KEY_TYPE" == "ed25519" ]]; then
    ssh-keygen -t ed25519 -C "$COMMENT" -f "$KEY_FILE" -N ""
elif [[ "$KEY_TYPE" == "rsa" ]]; then
    ssh-keygen -t rsa -b "$KEY_BITS" -C "$COMMENT" -f "$KEY_FILE" -N ""
else # ecdsa
    ssh-keygen -t ecdsa -b 521 -C "$COMMENT" -f "$KEY_FILE" -N ""
fi

if [[ ! -f "$KEY_FILE" ]]; then
    print_error "Failed to generate SSH key"
    exit 1
fi

print_success "SSH key generated successfully!"

# Set proper permissions
chmod 600 "$KEY_FILE"
chmod 644 "$KEY_FILE.pub"

# Copy key to server
print_info "Copying public key to $REMOTE_USER@$HOST:$PORT..."

# Manual fallback: append the public key to the server's authorized_keys.
# Reads the key via stdin redirection (no useless cat) and returns ssh's exit status.
copy_key_manual() {
    ssh "${SSH_NOMUX[@]}" -p "$PORT" "$REMOTE_USER@$HOST" \
        "$APPEND_KEY_CMD" \
        < "$KEY_FILE.pub"
}

# Try ssh-copy-id first, fall back to the manual method if it is missing or fails.
# Each command is the condition of an if, so set -e does not abort before we react.
# -f skips ssh-copy-id's "already installed?" login: the key is brand new, and any
# other key in the config could satisfy that login and get the install skipped.
if command -v ssh-copy-id >/dev/null 2>&1; then
    if ssh-copy-id -f "${SSH_NOMUX[@]}" -i "$KEY_FILE.pub" -p "$PORT" "$REMOTE_USER@$HOST"; then
        print_success "Public key copied successfully using ssh-copy-id"
    else
        print_warning "ssh-copy-id failed, trying manual method..."
        if copy_key_manual; then
            print_success "Public key copied successfully using manual method"
        else
            print_error "Failed to copy public key to server"
            exit 1
        fi
    fi
else
    print_info "ssh-copy-id not found, using manual method..."
    if copy_key_manual; then
        print_success "Public key copied successfully"
    else
        print_error "Failed to copy public key to server"
        exit 1
    fi
fi

# Update ~/.ssh/config
print_info "Updating SSH config..."

# Offer to set up (or complete) a "Host *" defaults block first, so the specific
# entry we add below lands above it (first-match-wins ordering).
ensure_catchall_block

TEMP_CONFIG=$(mktemp)

# Create SSH config entry
CONFIG_ENTRY="

# $COMMENT
Host $ALIAS
    HostName $HOST
    User $REMOTE_USER
    Port $PORT
    IdentityFile $KEY_FILE
    IdentitiesOnly yes
"

# Check if config file exists and if this host is already configured
if [[ -f "$SSH_CONFIG" ]]; then
    if host_exists "$ALIAS" "$SSH_CONFIG"; then
        print_warning "Host '$ALIAS' already exists in SSH config."
        read -p "Do you want to replace it? (y/N): " -n 1 -r
        echo
        if [[ $REPLY =~ ^[Yy]$ ]]; then
            backup_config
            # Remove the existing block, including the comment/blank lines that head it,
            # then re-insert the new entry above the "Host *" catch-all. Only a
            # Host/Match line ends a block (blank lines inside one don't), and
            # buffered comment/blank lines are dropped when they turn out to be
            # interior to the removed block and flushed (kept) otherwise.
            REMOVED=$(mktemp)
            awk -v host="$ALIAS" "$AWK_HOST_FUNCS"'
                function flush() { printf "%s", buf; buf = "" }
                /^[[:space:]]*[Hh]ost[[:space:]]/ {
                    skip = 0
                    if (host_line_matches(host)) {
                        # Keep a grouped "Host a b" block for its other aliases;
                        # drop only the one being replaced.
                        rest = ""
                        for (i = 2; i <= NF; i++) if ($i != host) rest = rest " " $i
                        if (rest != "") { flush(); print $1 rest; next }
                        skip = 1; buf = ""; next
                    }
                    flush(); print; next
                }
                /^[[:space:]]*[Mm]atch[[:space:]]/ { skip = 0; flush(); print; next }
                /^[[:space:]]*#/ || /^[[:space:]]*$/ { buf = buf $0 "\n"; next }
                { if (skip) { buf = ""; next } flush(); print }
                END { if (!skip) flush() }
            ' "$SSH_CONFIG" > "$REMOVED"
            insert_config_entry "$REMOVED" "$TEMP_CONFIG"
            rm -f "$REMOVED"
            mv "$TEMP_CONFIG" "$SSH_CONFIG"
            print_success "SSH config updated (replaced existing entry)"
        else
            print_info "SSH config left unchanged"
        fi
    else
        # Add new entry above the "Host *" catch-all (first-match-wins ordering)
        backup_config
        insert_config_entry "$SSH_CONFIG" "$TEMP_CONFIG"
        mv "$TEMP_CONFIG" "$SSH_CONFIG"
        print_success "SSH config updated (new entry added)"
    fi
else
    # Create new config file
    echo "$CONFIG_ENTRY" > "$SSH_CONFIG"
    print_success "SSH config created"
fi

# Set proper permissions on config file
chmod 600 "$SSH_CONFIG"

# Test the connection
print_info "Testing SSH connection..."
if ssh "${SSH_NOMUX[@]}" -o ConnectTimeout=10 -o BatchMode=yes "$ALIAS" "echo 'SSH connection successful'" 2>/dev/null; then
    print_success "SSH connection test passed!"
else
    print_warning "SSH connection test failed. This might be normal if the server doesn't allow non-interactive connections."
fi

# Display summary
print_success "Setup completed successfully!"
echo
print_info "Summary:"
echo "  ✓ SSH key generated: $KEY_FILE"
echo "  ✓ Public key copied to server"
echo "  ✓ SSH config updated"
echo
print_info "You can now connect using:"
echo "  ssh $ALIAS"
echo
print_info "Or test the connection:"
echo "  ssh -v $ALIAS"

# Display the generated config entry
print_info "SSH Config entry added:"
echo "$CONFIG_ENTRY"

rm -f "$TEMP_CONFIG" 2>/dev/null || true

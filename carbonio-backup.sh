#!/usr/bin/env bash
# =============================================================================
#  carbonio-backup.sh  --  Backup & restore for Carbonio CE
#
#  Backs up, per account:
#    - all mailbox data (mail, contacts, calendars, tasks, briefcase) as .tgz
#    - the full LDAP account entry (attributes, preferences, filters,
#      forwarding, password hash, COS, quota, ...)
#    - aliases
#    - signatures (and identities / data sources for reference)
#  Plus, per domain:
#    - distribution lists with their attributes, members and aliases
#    - the domain entry (for reference)
#
#  Restores all of the above onto the same or a fresh Carbonio server.
#
#  Backup types:
#    full         complete mailbox export of every account
#    incremental  LDAP data is still saved completely (it is small), but the
#                 mailbox export only contains items dated after the last
#                 successful export of that account in the current chain
#                 (last full backup + its incrementals). Restoring an
#                 incremental automatically replays the full + all incrementals.
#                 NOTE: deletions, moves and flag changes of OLD items are not
#                 captured -- run a full backup regularly (e.g. weekly).
#
#  NOT covered (use a VM snapshot / cold copy of /opt/zextras for these):
#    Carbonio Files (Drive), Chats, server config, certificates, DKIM keys,
#    dynamic groups, calendar resources, sharing/delegation rights (zimbraACE).
#
#  Run as the zextras user.   Usage:  carbonio-backup.sh help
# =============================================================================

set -o pipefail
umask 077

VERSION="1.1"

# ----------------------------- configuration ---------------------------------
# All can be overridden via environment variables or command-line options.
BACKUP_ROOT="${BACKUP_ROOT:-/backup/carbonio}"     # put this on ANOTHER disk / NAS
REST_URL="${REST_URL:-http://127.0.0.1:8080}"      # mailboxd REST endpoint
KEEP_DAYS="${KEEP_DAYS:-14}"                       # retention for backup chains
LOCK_FILE="${LOCK_FILE:-/tmp/carbonio-backup.lock}"
# -----------------------------------------------------------------------------

export PATH="/opt/zextras/bin:/opt/zextras/common/bin:/usr/local/bin:/usr/bin:/bin:${PATH}"
export LDAPTLS_REQCERT="${LDAPTLS_REQCERT:-never}"

# Attributes that must NOT be copied back (system-generated, id references,
# or handled separately). Lower-case, space-delimited.
ACCOUNT_SKIP=" dn objectclass uid mail zimbraid zimbramailhost zimbramailtransport \
zimbracreatetimestamp zimbramaildeliveryaddress zimbramailalias zimbracosid \
zimbralastlogontimestamp zimbraauthtokens zimbraauthtokenvalidityvalue \
zimbracsrftokendata zimbraprefdefaultsignatureid zimbraprefforwardreplysignatureid zimbraace zimbramemberof zimbrachildaccount \
zimbraprefchildvisibleaccount zimbrapasswordhistory userpassword \
zimbramailboxlocator zimbrapasswordlockoutfailuretime zimbrapasswordlockoutlockedtime "

DL_SKIP=" dn objectclass uid mail zimbraid zimbramailhost zimbracreatetimestamp \
zimbramailalias zimbramailforwardingaddress zimbraace zimbramemberof "

ACCT_FILTER='(&(objectClass=zimbraAccount)(!(objectClass=zimbraCalendarResource))(!(zimbraIsSystemResource=TRUE))(!(zimbraIsSystemAccount=TRUE)))'

ERRORS=0
WARNINGS=0
LOG_FILE=""
DRY=0
TMPD=""

# ------------------------------- helpers -------------------------------------
log()  { local m; m="$(date '+%F %T') $*"; printf '%s\n' "$m" >&2; [[ -n $LOG_FILE ]] && printf '%s\n' "$m" >> "$LOG_FILE"; }
warn() { log "WARNING: $*"; WARNINGS=$((WARNINGS + 1)); }
err()  { log "ERROR: $*";   ERRORS=$((ERRORS + 1)); }
die()  { log "FATAL: $*"; exit 2; }

cleanup() { [[ -n $TMPD && -d $TMPD ]] && rm -rf "$TMPD"; }
trap cleanup EXIT

lc() { printf '%s' "${1,,}"; }

require_zextras() {
    [[ $(id -un) == "zextras" ]] || die "run this script as the zextras user (su - zextras)"
    command -v zmprov    >/dev/null || die "zmprov not found"
    command -v zmmailbox >/dev/null || die "zmmailbox not found"
    command -v ldapsearch >/dev/null || die "ldapsearch not found (expected in /opt/zextras/common/bin)"
}

get_lock() {
    exec 9>"$LOCK_FILE" || die "cannot open lock file $LOCK_FILE"
    flock -n 9 || die "another instance is already running"
}

# ------------------------------- LDAP ----------------------------------------
ldap_init() {
    TMPD="$(mktemp -d)"
    LDAP_URL="$(zmlocalconfig -s -m nokey ldap_url 2>/dev/null | awk '{print $1}')"
    LDAP_DN="$(zmlocalconfig -s -m nokey zimbra_ldap_userdn 2>/dev/null)"
    printf '%s' "$(zmlocalconfig -s -m nokey zimbra_ldap_password 2>/dev/null)" > "$TMPD/.ldappw"
    [[ -n $LDAP_URL && -n $LDAP_DN && -s $TMPD/.ldappw ]] || die "could not read LDAP settings via zmlocalconfig"
    ldap -b "cn=zimbra" -s base "(objectClass=*)" dn >/dev/null \
        || die "LDAP bind to $LDAP_URL failed"
}

# ldap <ldapsearch args...>  -> LDIF on stdout, unwrapped
ldap() {
    ldapsearch -LLL -o ldif-wrap=no -x -H "$LDAP_URL" -D "$LDAP_DN" -y "$TMPD/.ldappw" "$@" 2>/dev/null
    local rc=$?
    # rc 32 = no such object (e.g. domain does not exist) -> not an error for callers
    [[ $rc -eq 0 || $rc -eq 32 ]]
}

domain_base() { local d="$1"; printf 'dc=%s' "${d//./,dc=}"; }

# ldap_exists <base> <filter>
ldap_exists() { [[ -n $(ldap -b "$1" "$2" dn | grep -m1 '^dn') ]]; }

# --------------------------- LDIF parsing ------------------------------------
LDIF_RE='^([A-Za-z0-9][A-Za-z0-9;-]*)(::?)[ ]?(.*)$'

# ldif_pairs <file> : emits NUL-separated  attr \0 value \0  pairs (base64 decoded)
ldif_pairs() {
    local line attr sep val
    while IFS= read -r line || [[ -n $line ]]; do
        [[ -z $line || $line == '#'* ]] && continue
        if [[ $line =~ $LDIF_RE ]]; then
            attr="${BASH_REMATCH[1]}"; sep="${BASH_REMATCH[2]}"; val="${BASH_REMATCH[3]}"
            if [[ $sep == "::" ]]; then
                val="$(printf '%s' "$val" | base64 -d 2>/dev/null; printf x)"; val="${val%x}"
            fi
            printf '%s\0%s\0' "$attr" "$val"
        fi
    done < "$1"
}

# ldif_get <file> <attr> : first value
ldif_get() {
    local a v want; want="$(lc "$2")"
    while IFS= read -r -d '' a && IFS= read -r -d '' v; do
        [[ $(lc "$a") == "$want" ]] && { printf '%s' "$v"; return 0; }
    done < <(ldif_pairs "$1")
    return 1
}

# ldif_get_all <file> <attr> : all values, one per line
ldif_get_all() {
    local a v want; want="$(lc "$2")"
    while IFS= read -r -d '' a && IFS= read -r -d '' v; do
        [[ $(lc "$a") == "$want" ]] && printf '%s\n' "$v"
    done < <(ldif_pairs "$1")
}

# split_ldif <infile> <outdir> <prefix> : one file per LDIF entry
split_ldif() {
    mkdir -p "$2"
    awk -v RS= -v dir="$2" -v p="$3" 'NF { f = sprintf("%s/%s%05d.ldif", dir, p, ++n); print > f; close(f) }' "$1"
}

# ------------------------------ zmprov ---------------------------------------
ZP_OUT=""
zp() {
    if (( DRY )); then
        log "[dry-run] zmprov -l $(printf '%q ' "$@")"
        ZP_OUT=""; return 0
    fi
    local rc
    ZP_OUT="$(zmprov -l "$@" 2>&1)"; rc=$?
    ZP_OUT="$(printf '%s\n' "$ZP_OUT" | grep -v -E ' (main|[A-Za-z-]+) INFO |log4j')"
    return $rc
}

# apply_attrs <ma|mdl> <target> attr value [attr value ...]
# Tries all at once; on failure retries one by one so a single bad attribute
# does not block the rest.
apply_attrs() {
    local cmd="$1" target="$2"; shift 2
    (( $# == 0 )) && return 0
    zp "$cmd" "$target" "$@" && return 0
    warn "bulk attribute update failed for $target ($(printf '%s' "$ZP_OUT" | tail -1)); retrying one by one"
    local -A seen=()
    local a v
    while (( $# >= 2 )); do
        a="$1"; v="$2"; shift 2
        if [[ -n ${seen[$a]:-} ]]; then
            zp "$cmd" "$target" "+$a" "$v" || warn "could not add value to $a on $target: $(printf '%s' "$ZP_OUT" | tail -1)"
        else
            seen[$a]=1
            zp "$cmd" "$target" "$a" "$v" || warn "could not set $a on $target: $(printf '%s' "$ZP_OUT" | tail -1)"
        fi
    done
}

# --------------------------- backup chains -----------------------------------
# A chain = one full backup + the incrementals that reference it in meta/base.
# Backups made before v1.1 have no meta/type and count as full.
backup_type() { if [[ -f $1/meta/type ]]; then cat "$1/meta/type"; else echo full; fi; }
backup_base() { if [[ -f $1/meta/base ]]; then cat "$1/meta/base"; else basename "$1"; fi; }

# latest_full <root> : name of the newest COMPLETE, non-selective full backup
latest_full() {
    local -a dirs=("$1"/20[0-9][0-9]-*/)
    local i b
    for (( i = ${#dirs[@]} - 1; i >= 0; i-- )); do
        b="${dirs[i]%/}"
        [[ -d $b && -e $b/COMPLETE && ! -e $b/meta/selective ]] || continue
        [[ $(backup_type "$b") == full ]] && { basename "$b"; return 0; }
    done
    return 1
}

# chain_dirs <root> <base-name> [upto-name] : chain members, oldest first
chain_dirs() {
    local root="$1" base="$2" upto="${3:-}" b n
    for b in "$root"/20[0-9][0-9]-*/; do
        b="${b%/}"; n="$(basename "$b")"
        [[ -d $b ]] || continue
        [[ -n $upto && $n > $upto ]] && continue
        if [[ $n == "$base" ]] || [[ $(backup_type "$b") == incremental && $(backup_base "$b") == "$base" ]]; then
            printf '%s\n' "$b"
        fi
    done
}

# dirname_epoch <backup-dir> : epoch of the YYYY-mm-dd_HHMMSS directory name
dirname_epoch() {
    local n; n="$(basename "$1")"
    date -d "${n:0:10} ${n:11:2}:${n:13:2}:${n:15:2}" +%s 2>/dev/null
}

# account_since <addr> <chain-dir...> : epoch of the last successful mailbox
# export of <addr> in the chain (empty if there is none)
account_since() {
    local addr="$1" b ts=""; shift
    for b in "$@"; do
        if [[ -s $b/accounts/$addr/mailbox.ts ]]; then
            ts="$(< "$b/accounts/$addr/mailbox.ts")"
        elif [[ -s $b/accounts/$addr/mailbox.tgz ]]; then
            ts="$(dirname_epoch "$b")"
        fi
    done
    printf '%s' "$ts"
}

# prune_old : remove whole chains whose newest member is older than KEEP_DAYS
prune_old() {
    local -A recent=()
    local b
    for b in "$BACKUP_ROOT"/20[0-9][0-9]-[0-9][0-9]-[0-9][0-9]_*/; do
        b="${b%/}"; [[ -d $b ]] || continue
        [[ -n $(find "$b" -maxdepth 0 -mtime +"$KEEP_DAYS" 2>/dev/null) ]] || recent[$(backup_base "$b")]=1
    done
    for b in "$BACKUP_ROOT"/20[0-9][0-9]-[0-9][0-9]-[0-9][0-9]_*/; do
        b="${b%/}"; [[ -d $b && $b != "$DEST" ]] || continue
        [[ -n ${recent[$(backup_base "$b")]:-} ]] && continue
        [[ -n $(find "$b" -maxdepth 0 -mtime +"$KEEP_DAYS" 2>/dev/null) ]] || continue
        log "removing old backup $b"
        rm -rf -- "$b"
    done
}

# ================================ BACKUP =====================================
do_backup() {
    local -A SEL=()
    local NOMAIL=0 INCR=0
    while (( $# )); do
        case "$1" in
            -a|--account) SEL[$(lc "$2")]=1; shift 2 ;;
            --full)       INCR=0; shift ;;
            -i|--incremental) INCR=1; shift ;;
            --no-mail)    NOMAIL=1; shift ;;
            --keep)       KEEP_DAYS="$2"; shift 2 ;;
            --dest)       BACKUP_ROOT="$2"; shift 2 ;;
            --rest-url)   REST_URL="$2"; shift 2 ;;
            *) die "unknown backup option: $1" ;;
        esac
    done

    require_zextras
    get_lock
    mkdir -p "$BACKUP_ROOT" || die "cannot create $BACKUP_ROOT"

    # --- incremental: find the chain to extend (before creating DEST) ---
    local BASE="" NOBASE=0
    local -a CHAIN=()
    if (( INCR )); then
        if BASE="$(latest_full "$BACKUP_ROOT")"; then
            mapfile -t CHAIN < <(chain_dirs "$BACKUP_ROOT" "$BASE")
        else
            INCR=0; NOBASE=1
        fi
    fi

    local TS DEST TYPE
    TS="$(date +%Y-%m-%d_%H%M%S)"
    DEST="$BACKUP_ROOT/$TS"
    mkdir -p "$DEST"/{meta,domains,accounts,dls} || die "cannot create $DEST"
    LOG_FILE="$DEST/backup.log"
    if (( INCR )); then TYPE=incremental; else TYPE=full; fi
    log "carbonio-backup $VERSION: starting $TYPE backup to $DEST"
    (( NOBASE )) && warn "no complete full backup found in $BACKUP_ROOT -- making a FULL backup instead of an incremental"
    (( INCR )) && log "incremental on top of full backup $BASE (chain of ${#CHAIN[@]} backup(s))"
    (( ${#SEL[@]} )) && log "selected accounts: ${!SEL[*]}"

    ldap_init

    # --- meta ---
    echo "$TYPE" > "$DEST/meta/type"
    (( INCR )) && echo "$BASE" > "$DEST/meta/base"
    (( ${#SEL[@]} )) && touch "$DEST/meta/selective"
    { echo "created: $(date -Is)"; echo "host: $(hostname -f 2>/dev/null || hostname)";
      echo "script: $VERSION"; echo "type: $TYPE"; (( INCR )) && echo "base: $BASE";
      zmcontrol -v 2>/dev/null | head -1; } > "$DEST/meta/info.txt"
    ldap -b "cn=cos,cn=zimbra" "(objectClass=zimbraCOS)" cn zimbraId > "$DEST/meta/cos.ldif" \
        || warn "could not read COS list"

    local DOMAINS=()
    mapfile -t DOMAINS < <(zmprov -l gad 2>/dev/null | grep -E '^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$')
    (( ${#DOMAINS[@]} )) || die "no domains found (zmprov -l gad)"
    printf '%s\n' "${DOMAINS[@]}" > "$DEST/meta/domains.txt"
    log "domains: ${DOMAINS[*]}"

    local d base f addr dn n_acc=0 n_dl=0
    for d in "${DOMAINS[@]}"; do
        base="$(domain_base "$d")"
        ldap -b "$base" -s base "(objectClass=zimbraDomain)" > "$DEST/domains/$d.ldif" \
            || warn "could not read domain entry $d"

        # ---- accounts ----
        local raw="$TMPD/acc-$d.ldif" sp="$TMPD/acc-$d"
        if ! ldap -b "$base" "$ACCT_FILTER" '*' > "$raw"; then err "account search failed for $d"; continue; fi
        split_ldif "$raw" "$sp" "a"
        for f in "$sp"/*.ldif; do
            [[ -e $f ]] || continue
            addr="$(ldif_get "$f" zimbraMailDeliveryAddress || ldif_get "$f" mail)"
            addr="$(lc "$addr")"
            [[ -z $addr ]] && continue
            (( ${#SEL[@]} )) && [[ -z ${SEL[$addr]:-} ]] && continue
            mkdir -p "$DEST/accounts/$addr"
            mv "$f" "$DEST/accounts/$addr/account.ldif"
            dn="$(ldif_get "$DEST/accounts/$addr/account.ldif" dn)"
            # child entries: signatures, identities, data sources
            ldap -b "$dn" -s one "(objectClass=*)" '*' > "$DEST/accounts/$addr/children.ldif" \
                || warn "could not read signatures/identities of $addr"
            n_acc=$((n_acc + 1))
        done

        # ---- distribution lists (always, also for single-account backups) ----
        local dlraw="$TMPD/dl-$d.ldif"
        if ldap -b "$base" "(objectClass=zimbraDistributionList)" '*' > "$dlraw"; then
            split_ldif "$dlraw" "$DEST/dls/$d" "dl"
            n_dl=$(( n_dl + $(find "$DEST/dls/$d" -name '*.ldif' 2>/dev/null | wc -l) ))
        else
            err "distribution list search failed for $d"
        fi
        # dynamic groups: saved for reference only
        ldap -b "$base" "(objectClass=zimbraGroup)" '*' > "$DEST/dls/$d.dynamic-groups.ldif" 2>/dev/null
        [[ -s $DEST/dls/$d.dynamic-groups.ldif ]] \
            && warn "domain $d has dynamic groups; they are saved for reference but NOT restored automatically" \
            || rm -f "$DEST/dls/$d.dynamic-groups.ldif"
    done
    log "saved $n_acc account(s) and $n_dl distribution list(s)"

    (( ${#SEL[@]} )) && for addr in "${!SEL[@]}"; do
        [[ -d $DEST/accounts/$addr ]] || err "selected account $addr not found"
    done

    # ---- mailbox data ----
    if (( NOMAIL )); then
        log "skipping mailbox data (--no-mail)"
    else
        local dir out i=0 since after q start
        for dir in "$DEST"/accounts/*/; do
            [[ -d $dir ]] || continue
            addr="$(basename "$dir")"; out="$dir/mailbox.tgz"
            i=$((i + 1))
            q=""
            if (( INCR )); then
                since="$(account_since "$addr" "${CHAIN[@]}")"
                if [[ -n $since ]]; then
                    # after: has day granularity and is exclusive -> go back one
                    # extra day; duplicates are skipped on restore
                    after="$(date -d "@$((since - 86400))" +%m/%d/%Y)"
                    q="&query=after:$after"
                    log "[$i/$n_acc] exporting mailbox $addr (items after $after)"
                else
                    log "[$i/$n_acc] exporting mailbox $addr (not in chain yet: complete export)"
                fi
            else
                log "[$i/$n_acc] exporting mailbox $addr"
            fi
            start="$(date +%s)"
            if zmmailbox -z -m "$addr" getRestURL -u "$REST_URL" "/?fmt=tgz$q" > "$out.part" 2> "$TMPD/zmm.err"; then
                if [[ -s $out.part ]] && gzip -t "$out.part" 2>/dev/null; then
                    mv "$out.part" "$out"
                    echo "$start" > "$dir/mailbox.ts"
                elif [[ -n $q && ! -s $out.part ]]; then
                    log "    no new items for $addr"
                    rm -f "$out.part"
                    echo "$start" > "$dir/mailbox.ts"
                else
                    err "mailbox export for $addr is not a valid archive"
                    rm -f "$out.part"
                fi
            else
                err "mailbox export failed for $addr: $(grep -v ' INFO ' "$TMPD/zmm.err" | tail -2 | tr '\n' ' ')"
                rm -f "$out.part"
            fi
        done
    fi

    # ---- finish ----
    local size; size="$(du -sh "$DEST" 2>/dev/null | cut -f1)"
    { echo "accounts: $n_acc"; echo "distribution_lists: $n_dl"; echo "errors: $ERRORS";
      echo "warnings: $WARNINGS"; echo "size: $size"; } >> "$DEST/meta/info.txt"
    if (( ERRORS == 0 )); then
        touch "$DEST/COMPLETE"
        log "backup finished OK: $DEST ($size, $WARNINGS warning(s))"
    else
        touch "$DEST/PARTIAL"
        log "backup finished WITH $ERRORS ERROR(S): $DEST ($size) -- see $LOG_FILE"
    fi

    # ---- retention (only after non-selective, successful backups) ----
    # Chains are removed as a whole, so a full backup is kept for as long as
    # any of its incrementals is still within KEEP_DAYS.
    if (( ${#SEL[@]} == 0 && ERRORS == 0 && KEEP_DAYS > 0 )); then
        prune_old
    fi
    (( ERRORS == 0 ))
}

# ================================ RESTORE ====================================
do_restore() {
    local SRC="" RESOLVE="skip" OVERWRITE=0 SKIP_MAIL=0 SKIP_DLS=0 SKIP_ACC=0 YES=0
    local -A SEL=()
    while (( $# )); do
        case "$1" in
            -a|--account)    SEL[$(lc "$2")]=1; shift 2 ;;
            --resolve)       RESOLVE="$2"; shift 2 ;;
            --overwrite)     OVERWRITE=1; shift ;;
            --skip-mail)     SKIP_MAIL=1; shift ;;
            --skip-dls)      SKIP_DLS=1; shift ;;
            --skip-accounts) SKIP_ACC=1; shift ;;
            --dry-run)       DRY=1; shift ;;
            --rest-url)      REST_URL="$2"; shift 2 ;;
            --yes)           YES=1; shift ;;
            -*) die "unknown restore option: $1" ;;
            *)  SRC="$1"; shift ;;
        esac
    done
    [[ -n $SRC ]] || die "usage: $0 restore <backup-dir> [options]"
    [[ -d $SRC && $SRC != /* ]] && SRC="$(cd "$SRC" && pwd)"
    [[ -d $SRC ]] || SRC="$BACKUP_ROOT/$SRC"
    [[ -d $SRC/accounts ]] || die "not a backup directory: $SRC"
    case "$RESOLVE" in skip|modify|replace|reset) ;; *) die "--resolve must be skip|modify|replace|reset" ;; esac
    if [[ $RESOLVE == reset && $YES -eq 0 && $DRY -eq 0 ]]; then
        die "--resolve reset EMPTIES the target mailboxes before import; add --yes to confirm"
    fi

    require_zextras
    get_lock
    local TS; TS="$(date +%Y-%m-%d_%H%M%S)"
    LOG_FILE="$BACKUP_ROOT/restore-$TS.log"
    mkdir -p "$BACKUP_ROOT" 2>/dev/null || LOG_FILE="/tmp/restore-$TS.log"
    local PWFILE="${LOG_FILE%.log}-passwords.txt"
    save_pw() { (( DRY )) && return 0; printf '%s\t%s\n' "$1" "$2" >> "$PWFILE"; chmod 600 "$PWFILE"; }
    log "carbonio-backup $VERSION: restoring from $SRC (resolve=$RESOLVE overwrite=$OVERWRITE dry-run=$DRY)"
    [[ -e $SRC/COMPLETE ]] || warn "backup is not marked COMPLETE -- some data may be missing"
    (( ${#SEL[@]} )) && log "selected accounts: ${!SEL[*]}"

    # ---- backups to take mailbox data from (incremental -> whole chain) ----
    # LDAP data (accounts, aliases, DLs) always comes from $SRC itself.
    local -a MAILSRC=("$SRC")
    if [[ $(backup_type "$SRC") == incremental ]]; then
        local root base m
        root="$(dirname "$SRC")"; base="$(backup_base "$SRC")"
        [[ -d $root/$base ]] || die "full backup $base (base of this incremental) not found in $root"
        mapfile -t MAILSRC < <(chain_dirs "$root" "$base" "$(basename "$SRC")")
        log "incremental backup: mailbox data is replayed from ${#MAILSRC[@]} backup(s):"
        for m in "${MAILSRC[@]}"; do
            log "    $(basename "$m") ($(backup_type "$m"))"
            [[ -e $m/COMPLETE ]] || warn "$(basename "$m") is not marked COMPLETE -- some data may be missing"
        done
    fi

    ldap_init

    # ---- collect accounts to restore ----
    local -a ACCS=()
    local f addr
    for f in "$SRC"/accounts/*/account.ldif; do
        [[ -e $f ]] || continue
        addr="$(basename "$(dirname "$f")")"
        (( ${#SEL[@]} )) && [[ -z ${SEL[$addr]:-} ]] && continue
        ACCS+=("$addr")
    done
    if (( ${#SEL[@]} )); then
        for addr in "${!SEL[@]}"; do [[ -d $SRC/accounts/$addr ]] || err "account $addr is not in this backup"; done
    fi
    log "${#ACCS[@]} account(s) to process"

    # ---- 1. domains ----
    local -A NEED_DOM=()
    for addr in "${ACCS[@]}"; do NEED_DOM[${addr#*@}]=1; done
    if (( ${#SEL[@]} == 0 )) && [[ -f $SRC/meta/domains.txt ]]; then
        while IFS= read -r f; do [[ -n $f ]] && NEED_DOM[$f]=1; done < "$SRC/meta/domains.txt"
    fi
    local d dtype
    for d in "${!NEED_DOM[@]}"; do
        if ldap_exists "$(domain_base "$d")" "(&(objectClass=zimbraDomain)(zimbraDomainName=$d))"; then continue; fi
        dtype=""; [[ -f $SRC/domains/$d.ldif ]] && dtype="$(ldif_get "$SRC/domains/$d.ldif" zimbraDomainType)"
        if [[ $dtype == alias ]]; then warn "alias domain $d not recreated automatically -- create it manually"; continue; fi
        log "creating domain $d"
        zp cd "$d" || err "could not create domain $d: $ZP_OUT"
    done

    # ---- 2. COS map (old id -> name -> new id) ----
    local -A COS_OLD=() COS_NEW=()
    local cid cname
    if [[ -s $SRC/meta/cos.ldif ]]; then
        split_ldif "$SRC/meta/cos.ldif" "$TMPD/cos-old" "c"
        for f in "$TMPD"/cos-old/*.ldif; do
            [[ -e $f ]] || continue
            cid="$(ldif_get "$f" zimbraId)"; cname="$(ldif_get "$f" cn)"
            [[ -n $cid ]] && COS_OLD[$cid]="$cname"
        done
    fi
    ldap -b "cn=cos,cn=zimbra" "(objectClass=zimbraCOS)" cn zimbraId > "$TMPD/cos-new.ldif"
    split_ldif "$TMPD/cos-new.ldif" "$TMPD/cos-new" "c"
    for f in "$TMPD"/cos-new/*.ldif; do
        [[ -e $f ]] || continue
        cname="$(ldif_get "$f" cn)"; cid="$(ldif_get "$f" zimbraId)"
        [[ -n $cname ]] && COS_NEW[$cname]="$cid"
    done

    # ---- 3. accounts ----
    local adir aldif created exists a v la tmp_pw hash dbase newdn
    local -a ARGS
    if (( SKIP_ACC )); then
        log "skipping account entries (--skip-accounts)"
    else
        for addr in "${ACCS[@]}"; do
            adir="$SRC/accounts/$addr"; aldif="$adir/account.ldif"
            dbase="$(domain_base "${addr#*@}")"
            created=0
            if ldap_exists "$dbase" "(&(objectClass=zimbraAccount)(zimbraMailDeliveryAddress=$addr))"; then
                exists=1
            else
                exists=0
                tmp_pw="$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | cut -c1-16)Aa1!"
                log "creating account $addr"
                if zp ca "$addr" "$tmp_pw"; then
                    created=1
                else
                    err "could not create account $addr: $(printf '%s' "$ZP_OUT" | tail -1)"; continue
                fi
            fi

            if (( created || OVERWRITE )); then
                (( exists )) && log "overwriting attributes of existing account $addr"
                ARGS=()
                local old_def_sig="" old_fwd_sig="" old_cos=""
                while IFS= read -r -d '' a && IFS= read -r -d '' v; do
                    la="$(lc "$a")"
                    case "$la" in
                        zimbracosid)                       old_cos="$v"; continue ;;
                        zimbraprefdefaultsignatureid)      old_def_sig="$v"; continue ;;
                        zimbraprefforwardreplysignatureid) old_fwd_sig="$v"; continue ;;
                        userpassword)                      hash="$v"; continue ;;
                    esac
                    [[ $ACCOUNT_SKIP == *" $la "* ]] && continue
                    ARGS+=("$a" "$v")
                done < <(ldif_pairs "$aldif")

                # COS by name
                if [[ -n $old_cos ]]; then
                    cname="${COS_OLD[$old_cos]:-}"
                    if [[ -n $cname && -n ${COS_NEW[$cname]:-} ]]; then
                        ARGS+=("zimbraCOSId" "${COS_NEW[$cname]}")
                    else
                        warn "$addr: COS '${cname:-$old_cos}' not found on this server, using default COS"
                    fi
                fi
                apply_attrs ma "$addr" "${ARGS[@]}"

                # password hash
                if [[ -n ${hash:-} ]]; then
                    if ! zp ma "$addr" userPassword "$hash"; then
                        if (( created )); then
                            warn "$addr: original password could not be restored; temporary password written to $PWFILE"
                            save_pw "$addr" "$tmp_pw"
                        else
                            warn "$addr: original password could not be restored (existing password kept)"
                        fi
                    fi
                elif (( created )); then
                    save_pw "$addr" "$tmp_pw"
                fi
                unset hash

                # signatures
                if [[ -s $adir/children.ldif ]]; then
                    rm -rf "$TMPD/sig"; split_ldif "$adir/children.ldif" "$TMPD/sig" "s"
                    newdn="$(ldap -b "$dbase" "(&(objectClass=zimbraAccount)(zimbraMailDeliveryAddress=$addr))" dn \
                             > "$TMPD/newdn.ldif" && ldif_get "$TMPD/newdn.ldif" dn)"
                    local -A SIGMAP=()
                    local sname sid nsid
                    for f in "$TMPD"/sig/*.ldif; do
                        [[ -e $f ]] || continue
                        [[ $'\n'"$(lc "$(ldif_get_all "$f" objectClass)")"$'\n' == *$'\n'zimbrasignature$'\n'* ]] || continue
                        sname="$(ldif_get "$f" zimbraSignatureName)"; sid="$(ldif_get "$f" zimbraSignatureId)"
                        [[ -z $sname ]] && continue
                        ARGS=()
                        while IFS= read -r -d '' a && IFS= read -r -d '' v; do
                            case "$(lc "$a")" in
                                zimbraprefmailsignature|zimbraprefmailsignaturehtml|zimbraprefmailsignaturecontacttype|zimbrasignaturecontactid)
                                    ARGS+=("$a" "$v") ;;
                            esac
                        done < <(ldif_pairs "$f")
                        zp csig "$addr" "$sname" "${ARGS[@]}" || \
                            { [[ $ZP_OUT == *xists* ]] && (( OVERWRITE )) && zp msig "$addr" "$sname" "${ARGS[@]}"; } || \
                            [[ $ZP_OUT == *xists* ]] || warn "$addr: signature '$sname' not restored: $(printf '%s' "$ZP_OUT" | tail -1)"
                        if [[ -n $sid && -n $newdn ]] && (( ! DRY )); then
                            ldap -b "$newdn" -s one "(&(objectClass=zimbraSignature)(zimbraSignatureName=$sname))" zimbraSignatureId > "$TMPD/nsig.ldif"
                            nsid="$(ldif_get "$TMPD/nsig.ldif" zimbraSignatureId)"
                            [[ -n $nsid ]] && SIGMAP[$sid]="$nsid"
                        fi
                    done
                    ARGS=()
                    [[ -n $old_def_sig && -n ${SIGMAP[$old_def_sig]:-} ]] && ARGS+=(zimbraPrefDefaultSignatureId "${SIGMAP[$old_def_sig]}")
                    [[ -n $old_fwd_sig && -n ${SIGMAP[$old_fwd_sig]:-} ]] && ARGS+=(zimbraPrefForwardReplySignatureId "${SIGMAP[$old_fwd_sig]}")
                    (( ${#ARGS[@]} )) && apply_attrs ma "$addr" "${ARGS[@]}"
                    unset SIGMAP
                fi
            else
                log "account $addr exists -- keeping its attributes/password (use --overwrite to replace)"
            fi

            # aliases (always: only missing ones are added)
            while IFS= read -r a; do
                [[ -z $a ]] && continue
                if ldap_exists "$(domain_base "${a#*@}")" "(|(mail=$a)(zimbraMailAlias=$a)(zimbraMailDeliveryAddress=$a))"; then continue; fi
                log "adding alias $a -> $addr"
                zp aaa "$addr" "$a" || warn "alias $a not added: $(printf '%s' "$ZP_OUT" | tail -1)"
            done < <(ldif_get_all "$aldif" zimbraMailAlias)
        done
    fi

    # ---- 4. distribution lists ----
    if (( SKIP_DLS )); then
        log "skipping distribution lists (--skip-dls)"
    else
        local -a DLFILES=()
        local dl m
        for f in "$SRC"/dls/*/*.ldif; do
            [[ -e $f ]] || continue
            if (( ${#SEL[@]} )); then
                # single-account restore: only DLs that contain a selected account
                local hit=0
                while IFS= read -r m; do [[ -n ${SEL[$(lc "$m")]:-} ]] && { hit=1; break; }; done \
                    < <(ldif_get_all "$f" zimbraMailForwardingAddress)
                (( hit )) || continue
            fi
            DLFILES+=("$f")
        done
        log "${#DLFILES[@]} distribution list(s) to process"

        # pass 1: create lists + attributes
        for f in "${DLFILES[@]}"; do
            dl="$(lc "$(ldif_get "$f" mail)")"; [[ -z $dl ]] && continue
            dbase="$(domain_base "${dl#*@}")"
            created=0
            if ! ldap_exists "$dbase" "(&(objectClass=zimbraDistributionList)(mail=$dl))"; then
                log "creating distribution list $dl"
                zp cdl "$dl" && created=1 || { err "could not create DL $dl: $(printf '%s' "$ZP_OUT" | tail -1)"; continue; }
            fi
            if (( created || OVERWRITE )); then
                ARGS=()
                while IFS= read -r -d '' a && IFS= read -r -d '' v; do
                    [[ $DL_SKIP == *" $(lc "$a") "* ]] && continue
                    ARGS+=("$a" "$v")
                done < <(ldif_pairs "$f")
                apply_attrs mdl "$dl" "${ARGS[@]}"
            fi
        done

        # pass 2: members + aliases (after all lists exist, so nested lists work)
        local -a ADD
        local -A CUR
        for f in "${DLFILES[@]}"; do
            dl="$(lc "$(ldif_get "$f" mail)")"; [[ -z $dl ]] && continue
            dbase="$(domain_base "${dl#*@}")"
            CUR=()
            if ldap -b "$dbase" "(&(objectClass=zimbraDistributionList)(mail=$dl))" zimbraMailForwardingAddress > "$TMPD/curdl.ldif"; then
                while IFS= read -r m; do [[ -n $m ]] && CUR[$(lc "$m")]=1; done < <(ldif_get_all "$TMPD/curdl.ldif" zimbraMailForwardingAddress)
            fi
            ADD=()
            while IFS= read -r m; do
                [[ -z $m ]] && continue
                (( ${#SEL[@]} )) && [[ -z ${SEL[$(lc "$m")]:-} ]] && continue
                [[ -n ${CUR[$(lc "$m")]:-} ]] && continue
                ADD+=("$m")
            done < <(ldif_get_all "$f" zimbraMailForwardingAddress)
            if (( ${#ADD[@]} )); then
                log "adding ${#ADD[@]} member(s) to $dl"
                zp adlm "$dl" "${ADD[@]}" || warn "members of $dl not (all) added: $(printf '%s' "$ZP_OUT" | tail -1)"
            fi
            (( ${#SEL[@]} )) && continue   # single-account restore: don't touch DL aliases
            while IFS= read -r a; do
                [[ -z $a ]] && continue
                ldap_exists "$(domain_base "${a#*@}")" "(|(mail=$a)(zimbraMailAlias=$a)(zimbraMailDeliveryAddress=$a))" && continue
                log "adding alias $a -> $dl"
                zp adla "$dl" "$a" || warn "DL alias $a not added: $(printf '%s' "$ZP_OUT" | tail -1)"
            done < <(ldif_get_all "$f" zimbraMailAlias)
        done
    fi

    # ---- 5. mailbox data ----
    if (( SKIP_MAIL )); then
        log "skipping mailbox data (--skip-mail)"
    else
        local i=0 tgz b res n_imp
        for addr in "${ACCS[@]}"; do
            i=$((i + 1)); n_imp=0
            for b in "${MAILSRC[@]}"; do
                tgz="$b/accounts/$addr/mailbox.tgz"
                [[ -s $tgz ]] || continue
                # 'reset' empties the mailbox: only for the first archive
                res="$RESOLVE"; [[ $RESOLVE == reset ]] && (( n_imp > 0 )) && res=modify
                n_imp=$((n_imp + 1))
                if (( DRY )); then
                    log "[dry-run] zmmailbox -z -m $addr postRestURL -u $REST_URL \"/?fmt=tgz&resolve=$res\" $tgz"
                    continue
                fi
                log "[$i/${#ACCS[@]}] importing mailbox $addr from $(basename "$b") ($(du -h "$tgz" | cut -f1), resolve=$res)"
                if ! zmmailbox -z -m "$addr" postRestURL -u "$REST_URL" "/?fmt=tgz&resolve=$res" "$tgz" > "$TMPD/zmm.out" 2>&1; then
                    err "mailbox import failed for $addr ($(basename "$b")): $(grep -v ' INFO ' "$TMPD/zmm.out" | tail -2 | tr '\n' ' ')"
                fi
            done
            (( n_imp )) || warn "no mailbox data in backup for $addr"
        done
    fi

    log "restore finished: $ERRORS error(s), $WARNINGS warning(s). Log: $LOG_FILE"
    [[ -s $PWFILE ]] && log "temporary passwords for newly created accounts: $PWFILE"
    (( ERRORS == 0 ))
}

# ============================== LIST / VERIFY ================================
do_list() {
    [[ -d $BACKUP_ROOT ]] || die "no backups in $BACKUP_ROOT"
    local b status acc type
    printf '%-20s %-12s %-9s %8s %6s  %s\n' "BACKUP" "TYPE" "STATUS" "SIZE" "ACCTS" "BASE"
    for b in "$BACKUP_ROOT"/20*/; do
        [[ -d $b ]] || continue
        b="${b%/}"
        if [[ -e $b/COMPLETE ]]; then status=OK; elif [[ -e $b/PARTIAL ]]; then status=PARTIAL; else status="RUNNING?"; fi
        type="$(backup_type "$b")"; [[ -e $b/meta/selective ]] && type="$type*"
        acc="$(find "$b/accounts" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)"
        printf '%-20s %-12s %-9s %8s %6s  %s\n' "$(basename "$b")" "$type" "$status" "$(du -sh "$b" | cut -f1)" "$acc" \
            "$([[ $type == incremental* ]] && backup_base "$b")"
    done
    echo "(* = only selected accounts)"
}

do_verify() {
    local SRC="${1:-}"
    [[ -n $SRC ]] || die "usage: $0 verify <backup-dir>"
    [[ -d $SRC ]] || SRC="$BACKUP_ROOT/$SRC"
    [[ -d $SRC/accounts ]] || die "not a backup directory: $SRC"
    local d ok=0 bad=0 missing=0 nochange=0
    if [[ $(backup_type "$SRC") == incremental ]]; then
        local base; base="$(backup_base "$SRC")"
        if [[ -d $(dirname "$SRC")/$base ]]; then
            echo "incremental on top of full backup $base"
        else
            echo "MISSING base full backup: $base"; bad=$((bad + 1))
        fi
    fi
    for d in "$SRC"/accounts/*/; do
        [[ -d $d ]] || continue
        if [[ ! -s $d/account.ldif ]]; then echo "MISSING account.ldif: $(basename "$d")"; bad=$((bad + 1)); continue; fi
        if [[ ! -e $d/mailbox.tgz ]]; then
            if [[ -s $d/mailbox.ts ]]; then nochange=$((nochange + 1)); else echo "NO MAILBOX: $(basename "$d")"; missing=$((missing + 1)); fi
            continue
        fi
        if gzip -t "$d/mailbox.tgz" 2>/dev/null; then ok=$((ok + 1)); else echo "CORRUPT: $(basename "$d")/mailbox.tgz"; bad=$((bad + 1)); fi
    done
    echo "verified: $ok OK, $nochange unchanged (incremental), $missing without mailbox, $bad bad"
    (( bad == 0 ))
}

usage() {
    cat <<EOF
carbonio-backup.sh $VERSION -- backup & restore for Carbonio CE  (run as zextras)

BACKUP
  $0 backup                         full backup of all accounts + distribution lists
  $0 backup -a user@dom [-a ...]    only these account(s) (DLs are always saved)
      --full                        full mailbox export (default)
      -i, --incremental             only mail items newer than the last export of
                                    each account in the current chain (last full
                                    backup + its incrementals). Falls back to a full
                                    backup when there is no complete full backup.
                                    Deletions/moves are not captured: run --full
                                    regularly, e.g. weekly full + daily incremental
      --no-mail                     only LDAP data (accounts/aliases/DLs), no mail
      --dest DIR                    backup root            (default: $BACKUP_ROOT)
      --keep DAYS                   delete backup chains whose newest backup is older
                                    than DAYS (default: $KEEP_DAYS, 0 = never)
      --rest-url URL                mailboxd REST URL      (default: $REST_URL)

RESTORE
  $0 restore <backup-dir> [options]
                                    for an incremental backup, the full backup and all
                                    incrementals up to <backup-dir> are replayed
      -a user@dom [-a ...]          only these account(s); they are also re-added
                                    to the distribution lists they were member of
      --dry-run                     show what would be done, change nothing
      --resolve skip|modify|replace|reset
                                    what to do with items that already exist in the
                                    mailbox (default: skip; reset needs --yes)
      --overwrite                   also overwrite attributes/password of accounts
                                    and DLs that already exist
      --skip-mail | --skip-dls | --skip-accounts

OTHER
  $0 list                           list backups
  $0 verify <backup-dir>            check that all mailbox archives are intact

Environment: BACKUP_ROOT, REST_URL, KEEP_DAYS
EOF
}

# ================================= main ======================================
cmd="${1:-help}"; shift || true
case "$cmd" in
    backup)  do_backup "$@" ;;
    restore) do_restore "$@" ;;
    list)    do_list ;;
    verify)  do_verify "$@" ;;
    help|-h|--help) usage ;;
    *) usage; exit 2 ;;
esac

#!/bin/bash
# SecurityTrails DNS history, WHOIS-associated domains, and reverse IP lookups

MODULE_NAME="securitytrails_recon"
MODULE_DESC="SecurityTrails DNS history (historical IPs), WHOIS-associated domains and reverse IP (review-only, never scanned)"

# Everything this module writes is for MANUAL scope review. Historical IPs may
# now belong to unrelated third parties and associated / co-hosted domains are
# not automatically in scope, so none of the outputs are fed to the port-scan,
# httpx or crawl modules.
#
# Subdomain listing is intentionally NOT done here: subfinder already queries
# SecurityTrails for subdomains in subdomain_enum.
#
# The API key is sent only as the "APIKEY" header, through a curl config read
# from stdin (curl -K -), so it never appears in a process command line, a URL
# or a log. Never use the ?apikey= query parameter.
#
# Tunables (environment, all optional):
#   SF_ST_MAX_HOSTS   hosts whose A/AAAA history is pulled (apex first)   [5, 0 = off]
#   SF_ST_MAX_PAGES   pages fetched per paginated request                 [2]
#   SF_ST_MAX_IPS     current IPs sent to reverse IP                      [5, 0 = off]
#   SF_ST_ASSOCIATED  WHOIS-associated domains lookup (1/0)               [1]
#   SF_ST_MAX_CALLS   hard ceiling on API requests per run                [50]
#   SF_ST_DELAY       seconds between API requests                        [1]
#   SF_ST_RETRIES     retries after HTTP 429                              [2]
#   SF_ST_BACKOFF     base back-off seconds after 429 (multiplied by try) [10]
#   SF_ST_CDN_ORG_REGEX  ERE matched (case-insensitive) against the org to
#                        flag CDN/WAF-owned IPs

ST_API_BASE="https://api.securitytrails.com/v1"
ST_DEFAULT_CDN_ORG_REGEX='cloudflare|akamai|fastly|cloudfront|incapsula|imperva|sucuri|stackpath|highwinds|edgecast|edgio|limelight|cdn77|cdnetworks|bunny|keycdn|azure front door|leaseweb cdn|gcore|g-core|verizon digital media'

# Print a non-negative integer from env var $1, or default $2 if unset/invalid.
_st_int() {
    local v="${!1:-}"
    if [[ "$v" =~ ^[0-9]+$ ]]; then echo "$v"; else echo "$2"; fi
}

# curl config carrying the auth header. printf is a shell builtin, so the key
# is never part of any process argv; it only travels over the pipe to curl.
_st_key_config() {
    local k="${SECURITYTRAILS_API_KEY//\\/\\\\}"
    k="${k//\"/\\\"}"
    printf 'header = "APIKEY: %s"\n' "$k"
}

# Short reason string from an API error body (.message), for warnings.
_st_reason() {
    local f="$1" r=""
    [[ -s "$f" ]] && r=$(jq -r '.message // .error // empty' "$f" 2>/dev/null | head -c 200 | tr -d '\n\r' || true)
    printf '%s' "${r:-no message}"
}

# One API request.
#   _st_request <METHOD> <path?query> <outfile> [json-body-file]
# Sets ST_HTTP to the HTTP status. Returns:
#   0  2xx with a JSON body
#   1  2xx but the body is not JSON (skip this request)
#   2  any other non-2xx except 429/401/404 (caller stops that feature)
#   3  abort everything (401 invalid key, 429 after retries, call budget hit)
#   4  404 - no data for this host/IP (caller moves on to the next one)
_st_request() {
    local method="$1" path="$2" out="$3" body="${4:-}"
    local -a extra=()
    [[ -n "$body" ]] && extra=(-H "Content-Type: application/json" --data-binary "@${body}")
    local attempt=0

    while :; do
        if (( ST_CALLS >= ST_MAX_CALLS )); then
            ST_HTTP="budget"
            [[ "$ST_BUDGET_WARNED" == "0" ]] && log_warn "SecurityTrails call budget reached (SF_ST_MAX_CALLS=${ST_MAX_CALLS}) - no further API requests"
            ST_BUDGET_WARNED=1
            ST_ABORT=1
            return 3
        fi
        (( ST_CALLS > 0 )) && sleep "$ST_DELAY"
        ST_CALLS=$((ST_CALLS + 1))

        ST_HTTP=$(_st_key_config | curl -sS -K - -X "$method" -o "$out" -w '%{http_code}' \
            --connect-timeout 10 --max-time 60 -H "Accept: application/json" "${extra[@]}" \
            "${ST_API_BASE}${path}" 2>/dev/null) || true
        ST_HTTP="${ST_HTTP:-000}"

        case "$ST_HTTP" in
            2??)
                if jq -e . "$out" >/dev/null 2>&1; then
                    return 0
                fi
                log_warn "SecurityTrails returned a non-JSON body (HTTP ${ST_HTTP}) for ${path%%\?*}"
                return 1
                ;;
            429)
                if (( attempt < ST_RETRIES )); then
                    attempt=$((attempt + 1))
                    local wait=$((ST_BACKOFF * attempt))
                    log_warn "SecurityTrails rate limit (HTTP 429) - retry ${attempt}/${ST_RETRIES} in ${wait}s"
                    sleep "$wait"
                    continue
                fi
                log_warn "SecurityTrails still rate-limited after ${ST_RETRIES} retries - stopping all SecurityTrails requests"
                ST_ABORT=1
                return 3
                ;;
            401)
                log_warn "SecurityTrails rejected the API key (HTTP 401: $(_st_reason "$out")) - stopping all SecurityTrails requests"
                ST_ABORT=1
                return 3
                ;;
            404)
                # No record for this host/IP: not a feature-level failure.
                return 4
                ;;
            *)
                return 2
                ;;
        esac
    done
}

# Fetch up to ST_MAX_PAGES pages of a paginated endpoint into <prefix>_p<N>.json.
#   _st_fetch_pages <METHOD> <path> <prefix> [json-body-file]
# Page count comes from top-level "pages" (DNS history) or "meta.total_pages"
# (associated, domains/list). Returns _st_request's code from the first failed
# page (1 on later pages just stops paging, 4/404 means no data), 0 otherwise.
_st_fetch_pages() {
    local method="$1" path="$2" prefix="$3" body="${4:-}"
    local page=1 total=1 rc out
    while (( page <= total && page <= ST_MAX_PAGES )); do
        out="${prefix}_p${page}.json"
        rc=0
        _st_request "$method" "${path}?page=${page}" "$out" "$body" || rc=$?
        if (( rc != 0 )); then
            (( rc == 2 )) && ST_LAST_REASON="HTTP ${ST_HTTP}: $(_st_reason "$out")"
            rm -f "$out"
            (( rc == 4 )) && return 0
            (( page > 1 && rc == 1 )) && return 0
            return "$rc"
        fi
        if (( page == 1 )); then
            total=$(jq -r '(.pages // .meta.total_pages // 1) | tonumber? // 1 | floor' "$out" 2>/dev/null || true)
            [[ "$total" =~ ^[0-9]+$ ]] || total=1
        fi
        page=$((page + 1))
    done
    return 0
}

# Current A/AAAA addresses of a hostname (plain DNS, no target traffic).
_st_resolve() {
    local host="$1"
    command -v dig &>/dev/null || return 0
    {
        dig +short +time=3 +tries=1 A "$host" 2>/dev/null || true
        dig +short +time=3 +tries=1 AAAA "$host" 2>/dev/null || true
    } | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$|^[0-9a-fA-F]*:[0-9a-fA-F:]+$' || true
}

_st_is_ipv4() { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }

# RFC 1918 / loopback / link-local / CGNAT / multicast and above.
_st_is_reserved_ipv4() {
    [[ "$1" =~ ^(0\.|10\.|127\.|169\.254\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.|2(2[4-9]|[3-5][0-9])\.) ]]
}

_st_valid_host() { [[ "$1" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ && "$1" == *.* ]]; }

module_init() {
    mkdir -p "${DIRS[SECURITYTRAILS]}"
    mkdir -p "${DIRS[SECURITYTRAILS_ARTIFACTS]}"

    if [[ -z "${SECURITYTRAILS_API_KEY:-}" ]]; then
        log_warn "Skipping SecurityTrails - SECURITYTRAILS_API_KEY not set"
        return 1
    fi
    if ! _st_valid_host "${DOMAIN,,}"; then
        log_warn "SecurityTrails lookups need a domain name (got: ${DOMAIN}) - skipping"
        return 1
    fi
    if ! command -v curl &>/dev/null || ! command -v jq &>/dev/null; then
        log_warn "curl and jq are required for SecurityTrails - skipping"
        return 1
    fi

    ST_MAX_HOSTS=$(_st_int SF_ST_MAX_HOSTS 5)
    ST_MAX_PAGES=$(_st_int SF_ST_MAX_PAGES 2)
    ST_MAX_IPS=$(_st_int SF_ST_MAX_IPS 5)
    ST_ASSOCIATED=$(_st_int SF_ST_ASSOCIATED 1)
    ST_MAX_CALLS=$(_st_int SF_ST_MAX_CALLS 50)
    ST_DELAY=$(_st_int SF_ST_DELAY 1)
    ST_RETRIES=$(_st_int SF_ST_RETRIES 2)
    ST_BACKOFF=$(_st_int SF_ST_BACKOFF 10)
    ST_CDN_ORG_REGEX="${SF_ST_CDN_ORG_REGEX:-$ST_DEFAULT_CDN_ORG_REGEX}"
    ST_CDN_ORG_REGEX="${ST_CDN_ORG_REGEX,,}"
    (( ST_MAX_PAGES < 1 )) && ST_MAX_PAGES=1

    if (( ST_MAX_HOSTS == 0 && ST_MAX_IPS == 0 )) && [[ "$ST_ASSOCIATED" == "0" ]]; then
        log_warn "All SecurityTrails lookups disabled (SF_ST_MAX_HOSTS=0, SF_ST_MAX_IPS=0, SF_ST_ASSOCIATED=0) - skipping"
        return 1
    fi

    ST_CALLS=0
    ST_HTTP=""
    ST_ABORT=0
    ST_BUDGET_WARNED=0
    ST_LAST_REASON=""

    ST_HISTORY_FILE="${DIRS[SECURITYTRAILS]}/${FILES[ST_DNS_HISTORY]}"
    ST_ASSOCIATED_FILE="${DIRS[SECURITYTRAILS]}/${FILES[ST_WHOIS_ASSOCIATED]}"
    ST_REVERSE_FILE="${DIRS[SECURITYTRAILS]}/${FILES[ST_REVERSE_IP_DOMAINS]}"
}

module_run() {
    log_info "Running SecurityTrails recon for: $DOMAIN"

    local art="${DIRS[SECURITYTRAILS_ARTIFACTS]}"
    # Fresh outputs on every (re)run so replays never double results.
    rm -f "$art"/*.json "$art"/*.tmp "$ST_HISTORY_FILE" "$ST_ASSOCIATED_FILE" "$ST_REVERSE_FILE"

    local work
    work="$(mktemp -d "${TMPDIR:-/tmp}/sf_st.XXXXXX")"

    # ------------------------------------------------------------------
    # Hosts for DNS history: apex first, then live hosts (httpx output),
    # falling back to all enumerated subdomains.
    # ------------------------------------------------------------------
    local hosts_file="$work/hosts.txt"
    local live="${DIRS[SUBDOMAINS]}/${FILES[LIVE_SUBDOMAINS]}"
    local all_subs="${DIRS[SUBDOMAINS]}/${FILES[SUBDOMAINS]}"
    local src=""
    if check_file "$live"; then src="$live"; elif check_file "$all_subs"; then src="$all_subs"; fi
    {
        echo "$DOMAIN"
        if [[ -n "$src" ]]; then
            sed -E 's#^[a-zA-Z]+://##; s#[/:].*$##' "$src" | tr 'A-Z' 'a-z' || true
        fi
    } | awk '!seen[$0]++' > "$work/hosts_all.txt"
    : > "$hosts_file"
    local h n=0
    if (( ST_MAX_HOSTS > 0 )); then
        while IFS= read -r h; do
            _st_valid_host "$h" || continue
            host_in_scope "$h" || continue
            echo "$h" >> "$hosts_file"
            n=$((n + 1))
            (( n >= ST_MAX_HOSTS )) && break
        done < "$work/hosts_all.txt"
    fi

    # Current DNS answers for those hosts (and always the apex).
    local current_ips="$work/current_ips.txt" apex_ips="$work/apex_ips.txt"
    _st_resolve "$DOMAIN" > "$apex_ips"
    {
        cat "$apex_ips"
        while IFS= read -r h; do
            [[ "$h" == "$DOMAIN" ]] && continue
            _st_resolve "$h"
        done < "$hosts_file"
    } | sort -u > "$current_ips"
    command -v dig &>/dev/null || log_warn "dig not found - cannot mark which historical IPs still resolve"

    # IPs other modules already know about (still never written back to them).
    local known_ips="$work/known_ips.txt"
    {
        [[ -s "${DIRS[SCANS]}/${FILES[IPS_FROM_SOURCES]}" ]] && cat "${DIRS[SCANS]}/${FILES[IPS_FROM_SOURCES]}"
        [[ -s "${DIRS[SCANS]}/${FILES[IPS_FROM_SMAP]}" ]] && cat "${DIRS[SCANS]}/${FILES[IPS_FROM_SMAP]}"
        [[ -s "${DIRS[SCANS]}/${FILES[WEB_SERVERS]}" ]] && awk '{print $1}' "${DIRS[SCANS]}/${FILES[WEB_SERVERS]}"
        # "<ip>:<port>/<transport>"
        [[ -s "${DIRS[SHODAN]}/${FILES[ALL_SHODAN_IPS]}" ]] && sed -E 's#:[0-9]+/[a-z]+$##' "${DIRS[SHODAN]}/${FILES[ALL_SHODAN_IPS]}"
        true
    } | awk 'NF {print $1}' | sort -u > "$known_ips"

    # CDN/WAF edge IPs tagged by smap_port_scan (cdncheck via dnsx), if present.
    local cdn_ips="${DIRS[SCANS]}/${FILES[CDN_IPS]}"
    [[ -s "$cdn_ips" ]] || cdn_ips=/dev/null

    # ------------------------------------------------------------------
    # Reverse-IP candidates: current apex IPv4s first, then ip_discovery's
    # IPs; CDN edges and reserved ranges skipped (CDN-by-org is applied after
    # DNS history, which supplies the org).
    # ------------------------------------------------------------------
    local rev_pool="$work/rev_pool.txt"
    {
        cat "$apex_ips"
        [[ -s "${DIRS[SCANS]}/${FILES[IPS_FROM_SOURCES]}" ]] && cat "${DIRS[SCANS]}/${FILES[IPS_FROM_SOURCES]}"
        true
    } | awk 'NF && !seen[$1]++ {print $1}' > "$rev_pool"

    # ------------------------------------------------------------------
    # Preflight: monthly quota vs worst-case call count.
    # ------------------------------------------------------------------
    local nhosts nrev planned
    nhosts=$(wc -l < "$hosts_file")
    nrev=$(grep -cE '^([0-9]{1,3}\.){3}[0-9]{1,3}$' "$rev_pool" || true)
    (( nrev > ST_MAX_IPS )) && nrev=$ST_MAX_IPS
    planned=$(( nhosts * 2 * ST_MAX_PAGES + nrev * ST_MAX_PAGES ))
    [[ "$ST_ASSOCIATED" != "0" ]] && planned=$(( planned + ST_MAX_PAGES ))
    (( planned > ST_MAX_CALLS - 1 )) && planned=$(( ST_MAX_CALLS - 1 ))
    log_info "SecurityTrails plan: ${nhosts} host(s) for DNS history, up to ${nrev} IP(s) for reverse IP, ${ST_MAX_PAGES} page(s) each - worst case ${planned} request(s)"

    local usage="$art/account_usage.json" rc=0
    _st_request GET "/account/usage" "$usage" || rc=$?
    if (( rc == 0 )); then
        local used allowed
        used=$(jq -r '.current_monthly_usage // empty' "$usage" 2>/dev/null || true)
        allowed=$(jq -r '.allowed_monthly_usage // empty' "$usage" 2>/dev/null || true)
        if [[ "$used" =~ ^[0-9]+$ && "$allowed" =~ ^[0-9]+$ ]]; then
            local remaining=$(( allowed - used ))
            log_info "SecurityTrails monthly usage: ${used}/${allowed} (${remaining} remaining)"
            if (( remaining < planned )); then
                log_warn "SecurityTrails quota too low: ${remaining} request(s) left, worst case needs ${planned} - skipping (lower SF_ST_MAX_HOSTS / SF_ST_MAX_PAGES / SF_ST_MAX_IPS to fit)"
                log_info "SecurityTrails API calls made: ${ST_CALLS}"
                rm -rf "$work"
                return 0
            fi
        else
            log_warn "SecurityTrails usage preflight returned no usage numbers - continuing within SF_ST_MAX_CALLS"
        fi
    elif (( rc == 3 )); then
        log_info "SecurityTrails API calls made: ${ST_CALLS}"
        rm -rf "$work"
        return 0
    else
        log_warn "SecurityTrails usage preflight unavailable (HTTP ${ST_HTTP}: $(_st_reason "$usage")) - continuing within SF_ST_MAX_CALLS"
    fi

    # ------------------------------------------------------------------
    # 1) DNS history (A + AAAA) -> historical IP candidates
    # ------------------------------------------------------------------
    local rows="$work/history_rows.tsv"
    : > "$rows"
    if (( nhosts > 0 && ST_ABORT == 0 )); then
        log_info "Pulling A/AAAA DNS history for ${nhosts} host(s)..."
        local type prefix history_on=1 safe
        while IFS= read -r h && (( history_on == 1 && ST_ABORT == 0 )); do
            safe="${h//[^a-z0-9.-]/_}"
            for type in a aaaa; do
                prefix="$art/history_${safe}_${type}"
                rc=0
                _st_fetch_pages GET "/history/${h}/dns/${type}" "$prefix" || rc=$?
                if (( rc == 2 )); then
                    log_warn "SecurityTrails DNS history unavailable (${ST_LAST_REASON}) - skipping remaining DNS history requests"
                    history_on=0
                    break
                elif (( rc == 3 )); then
                    break
                fi
            done
            compgen -G "$art/history_${safe}_*_p*.json" >/dev/null || continue
            # values[].ip is documented for A records. The AAAA value field
            # name is NOT documented - ".ipv6" is an unverified guess, so both
            # are tried. One row per IP: earliest first_seen, latest last_seen.
            jq -rs --arg host "$h" '
                [ .[] | .records[]? as $r
                  | ($r.values // [])[]
                  | (.ip // .ipv6 // empty) as $ip
                  | { ip: $ip,
                      first: ($r.first_seen // ""),
                      last: ($r.last_seen // ""),
                      org: (($r.organizations // []) | map(select(. != null)) | join("; ")) } ]
                | group_by(.ip)[]
                | [ .[0].ip, $host,
                    ((map(.first) | map(select(. != "")) | min) // "-"),
                    ((map(.last)  | map(select(. != "")) | max) // "-"),
                    ((map(.org) | map(select(. != "")) | unique | join("; ")) as $o
                      | if $o == "" then "-" else $o end) ]
                | @tsv
            ' "$art/history_${safe}"_*_p*.json >> "$rows" 2>/dev/null || true
        done < "$hosts_file"
    fi

    # Annotate:
    #   cdn    cdn_edge  in smap_port_scan's cdn_ips.txt (cdncheck)
    #          cdn_org   every listed org matches SF_ST_CDN_ORG_REGEX
    #          cdn_org?  only some do. SecurityTrails lists organizations per
    #                    history record, and one record can hold several IPs,
    #                    so a mixed list may belong to a different IP.
    #          -         no CDN indication
    #   status current (resolves now) / known (in another module's IP output)
    #          / historical-only
    {
        printf '# ip\thostname\tfirst_seen\tlast_seen\torganization\tcdn\tstatus\n'
        awk -F'\t' -v OFS='\t' -v re="$ST_CDN_ORG_REGEX" '
            FILENAME == ARGV[1] { cdn[$1] = 1; next }
            FILENAME == ARGV[2] { cur[$1] = 1; next }
            FILENAME == ARGV[3] { known[$1] = 1; next }
            NF >= 5 {
                c = "-"
                if ($1 in cdn) c = "cdn_edge"
                else if (re != "" && $5 != "-") {
                    n = split($5, orgs, "; "); m = 0
                    for (i = 1; i <= n; i++) if (tolower(orgs[i]) ~ re) m++
                    if (m == n) c = "cdn_org"; else if (m > 0) c = "cdn_org?"
                }
                s = ($1 in cur) ? "current" : (($1 in known) ? "known" : "historical-only")
                print $1, $2, $3, $4, $5, c, s
            }
        ' "$cdn_ips" "$current_ips" "$known_ips" "$rows" | sort -t$'\t' -k2,2 -k4,4r -k1,1
    } > "$ST_HISTORY_FILE"
    local hist_n hist_only_n
    hist_n=$(grep -vc '^#' "$ST_HISTORY_FILE" || true)
    hist_only_n=$(awk -F'\t' '!/^#/ && $7 == "historical-only"' "$ST_HISTORY_FILE" | wc -l)
    (( hist_n == 0 )) && rm -f "$ST_HISTORY_FILE"

    # ------------------------------------------------------------------
    # 2) WHOIS-associated domains (same registrant email per SecurityTrails)
    # ------------------------------------------------------------------
    local assoc_n=0
    if [[ "$ST_ASSOCIATED" != "0" ]] && (( ST_ABORT == 0 )); then
        log_info "Looking up WHOIS-associated domains..."
        rc=0
        _st_fetch_pages GET "/domain/${DOMAIN}/associated" "$art/associated" || rc=$?
        if (( rc == 2 )); then
            log_warn "SecurityTrails associated domains unavailable (${ST_LAST_REASON}) - skipped"
        fi
        if compgen -G "$art/associated_p*.json" >/dev/null; then
            jq -r '.records[]?.hostname // empty' "$art"/associated_p*.json 2>/dev/null \
                | tr 'A-Z' 'a-z' | awk -v d="$DOMAIN" 'NF && $0 != d' | sort -u > "$ST_ASSOCIATED_FILE" || true
            assoc_n=$(wc -l < "$ST_ASSOCIATED_FILE")
            (( assoc_n == 0 )) && rm -f "$ST_ASSOCIATED_FILE"
        fi
    fi

    # ------------------------------------------------------------------
    # 3) Reverse IP: other domains on the target's current IPs
    # ------------------------------------------------------------------
    local rev_n=0 rev_q=0
    if (( ST_MAX_IPS > 0 && ST_ABORT == 0 )); then
        local ip skipped_cdn=0 body
        local rev_rows="$work/rev_rows.tsv"
        : > "$rev_rows"
        body="$work/body.json"
        while IFS= read -r ip && (( rev_q < ST_MAX_IPS && ST_ABORT == 0 )); do
            _st_is_ipv4 "$ip" || continue
            _st_is_reserved_ipv4 "$ip" && continue
            if grep -qxF "$ip" "$cdn_ips" 2>/dev/null \
               || awk -F'\t' -v ip="$ip" '$1 == ip && ($6 == "cdn_edge" || $6 == "cdn_org") { f = 1 } END { exit !f }' "$ST_HISTORY_FILE" 2>/dev/null; then
                skipped_cdn=$((skipped_cdn + 1))
                continue
            fi
            jq -n --arg ip "$ip" '{filter: {ipv4: $ip}}' > "$body"
            rev_q=$((rev_q + 1))
            rc=0
            _st_fetch_pages POST "/domains/list" "$art/reverse_${ip}" "$body" || rc=$?
            if (( rc == 2 )); then
                log_warn "SecurityTrails reverse IP unavailable (${ST_LAST_REASON}) - skipping remaining reverse IP requests"
                break
            elif (( rc == 3 )); then
                break
            fi
            compgen -G "$art/reverse_${ip}_p*.json" >/dev/null || continue
            jq -r --arg ip "$ip" '.records[]?.domain // empty | [$ip, ascii_downcase] | @tsv' \
                "$art/reverse_${ip}"_p*.json >> "$rev_rows" 2>/dev/null || true
        done < "$rev_pool"
        (( skipped_cdn > 0 )) && log_info "Skipped ${skipped_cdn} CDN/WAF IP(s) for reverse IP (shared edges list unrelated sites)"

        if [[ -s "$rev_rows" ]]; then
            local dom in_scope
            {
                printf '# ip\tdomain\tin_scope\n'
                sort -u "$rev_rows" | while IFS=$'\t' read -r ip dom; do
                    in_scope=no
                    host_in_scope "$dom" && in_scope=yes
                    printf '%s\t%s\t%s\n' "$ip" "$dom" "$in_scope"
                done
            } > "$ST_REVERSE_FILE"
            rev_n=$(grep -vc '^#' "$ST_REVERSE_FILE" || true)
        fi
    fi

    rm -rf "$work"

    log_info "SecurityTrails API calls made: ${ST_CALLS}"
    log_info "Found ${hist_n} historical IP record(s) (${hist_only_n} historical-only), ${assoc_n} WHOIS-associated domain(s), ${rev_n} reverse-IP domain(s) on ${rev_q} IP(s)"
    if (( hist_n + assoc_n + rev_n > 0 )); then
        log_info "Review-only results in ${DIRS[SECURITYTRAILS]} - verify ownership before adding anything to scope"
    fi

    return 0
}

module_cleanup() {
    log_debug "Cleaning up SecurityTrails recon artifacts"
}

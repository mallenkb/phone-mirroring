# Keychain may list a revoked identity as valid until its first trust check.
# Match the exact leaf by fingerprint, then evaluate it before packaging.
trusted_signing_certificate() (
  local hash="$1" team="$2" cert
  cert="$(mktemp)" || exit 1
  trap "rm -f $(printf '%q' "$cert")" EXIT
  security find-certificate -a -Z -p | awk -v hash="$hash" '
    /^SHA-1 hash:/ { selected = ($3 == hash) }
    /^-----BEGIN CERTIFICATE-----/ { copying = selected }
    copying { print }
    /^-----END CERTIFICATE-----/ { copying = 0 }
  ' > "$cert" || exit 1
  [[ -s "$cert" ]] || exit 1
  if [[ -n "$team" ]]; then
    openssl x509 -in "$cert" -noout -subject -nameopt RFC2253 |
      grep -F ",OU=$team," >/dev/null || exit 1
  fi
  security verify-cert -p codeSign -c "$cert" >/dev/null
)

select_signing_identity() {
  local identities candidates candidate team="${DEVELOPMENT_TEAM:-982T43ATCM}"
  if [[ "${SIGNING_IDENTITY:-}" == "-" ]]; then return 0; fi
  identities="$(security find-identity -v -p codesigning)"
  if [[ -n "${SIGNING_IDENTITY:-}" ]]; then
    team="" # An explicit identity may be a distribution certificate.
  elif [[ "$identities" != *"Apple Development:"* && "${CI:-}" == true ]]; then
    # CI signs the staged bundle again in the distribution step.
    SIGNING_IDENTITY="-"
    return 0
  fi
  candidates="$(printf '%s\n' "$identities" | awk -v requested="${SIGNING_IDENTITY:-}" '
    $1 ~ /^[0-9]+\)$/ && length($2) == 40 && $2 ~ /^[[:xdigit:]]+$/ && /"[[:space:]]*$/ {
      if (requested == "" && index($0, "\"Apple Development:")) print $2
      else if (requested != "" && (toupper($2) == toupper(requested) || index($0, "\"" requested "\""))) print $2
    }')"
  while IFS= read -r candidate; do
    [[ -n "$candidate" ]] || continue
    if trusted_signing_certificate "$candidate" "$team"; then
      SIGNING_IDENTITY="$candidate"
      return 0
    fi
  done <<< "$candidates"
  echo "error: no trusted signing certificate for ${team:-$SIGNING_IDENTITY}. Check the team’s certificates in Xcode Settings > Accounts." >&2
  return 1
}

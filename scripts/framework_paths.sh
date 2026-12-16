# Sourced by the app packagers and the release verifier.
# SwiftPM embeds absolute build and toolchain directories in its command-line
# product. The packaged app must resolve Sparkle from Contents/Frameworks.
framework_paths() {
  otool -arch all -l "$1" | awk '
    $1 == "cmd" { rpath = ($2 == "LC_RPATH") }
    rpath && $1 == "path" {
      sub(/^[[:space:]]*path /, "")
      sub(/ \(offset [0-9]+\)$/, "")
      if (!seen[$0]++) print
      rpath = 0
    }'
}

verify_framework_paths() {
  local paths path embedded=false
  paths="$(framework_paths "$1")" || return 1
  while IFS= read -r path; do
    case "$path" in
      '@executable_path/../Frameworks') embedded=true ;;
      /usr/lib/swift) ;;
      *) echo "error: unexpected packaged framework search path: $path" >&2; return 1 ;;
    esac
  done <<< "$paths"
  if [[ "$embedded" != true ]]; then
    echo "error: missing app framework search path in $1" >&2
    return 1
  fi
}

ensure_framework_rpath() {
  local executable="$1" paths path embedded=false
  local -a edits=()
  paths="$(framework_paths "$executable")" || return 1
  while IFS= read -r path; do
    case "$path" in
      '@executable_path/../Frameworks') embedded=true ;;
      /usr/lib/swift|'') ;;
      *) edits+=(-delete_rpath "$path") ;;
    esac
  done <<< "$paths"
  if [[ "$embedded" != true ]]; then
    edits+=(-add_rpath '@executable_path/../Frameworks')
  fi
  if (( ${#edits[@]} )); then
    install_name_tool "${edits[@]}" "$executable"
  fi
  verify_framework_paths "$executable"
}

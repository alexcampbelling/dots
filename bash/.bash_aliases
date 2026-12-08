# Custom aliases and shared shell functions (bash + zsh).
# Managed in the dots repo: ~/dots/bash/.bash_aliases
# Setup: stow -t ~ bash (symlinked as ~/.bash_aliases)
# Sourced by ~/.bashrc (bash) and ~/.zshrc (zsh).

# encrypt-message [OUTPUT_FILE]
#
# Pick a recipient from your GPG keyring, paste a message, finish with Ctrl-D,
# and get armored ciphertext on stdout (or in OUTPUT_FILE).
#
#   encrypt-message              # print ciphertext
#   encrypt-message note.asc     # save ciphertext to note.asc
#   encrypt-message | wl-copy    # copy ciphertext to clipboard
encrypt-message() {
  local contacts choice count selection fpr uid out message

  command -v gpg >/dev/null 2>&1 || {
    printf 'encrypt-message: gpg is not installed\n' >&2
    return 1
  }

  # One line per usable key: number<TAB>fingerprint<TAB>primary UID.
  # Skip revoked, expired, disabled, and invalid keys.
  contacts=$(gpg --list-keys --with-colons 2>/dev/null | awk -F: '
    $1 == "pub" {
      fpr = ""
      got_fpr = 0
      uid_done = 0
      valid = ($2 != "r" && $2 != "e" && $2 != "d" && $2 != "i")
    }
    $1 == "fpr" && !got_fpr {
      fpr = $10
      got_fpr = 1
    }
    $1 == "uid" && valid && !uid_done {
      n++
      printf "%d\t%s\t%s\n", n, fpr, $10
      uid_done = 1
    }
  ')

  if [ -z "$contacts" ]; then
    printf 'encrypt-message: no usable public keys in the keyring\n' >&2
    return 1
  fi

  count=$(printf '%s\n' "$contacts" | awk 'END { print NR }')
  printf '%s\n' "$contacts" | awk -F'\t' '{ printf "%2d) %s\n", $1, $3 }' >&2

  while :; do
    printf 'Recipient number (1-%d): ' "$count" >&2
    read -r choice || return 1
    case "$choice" in
      ''|*[!0-9]*)
        printf 'Enter a number between 1 and %d.\n' "$count" >&2
        continue
        ;;
    esac
    [ "$choice" -ge 1 ] && [ "$choice" -le "$count" ] && break
    printf 'Enter a number between 1 and %d.\n' "$count" >&2
  done

  selection=$(printf '%s\n' "$contacts" | awk -F'\t' -v n="$choice" '$1 == n { print; exit }')
  fpr=$(printf '%s\n' "$selection" | cut -f2)
  uid=$(printf '%s\n' "$selection" | cut -f3-)

  printf 'Encrypting to: %s\n' "$uid" >&2
  printf 'Message (paste it, then press Ctrl-D on a new line):\n' >&2
  message=$(cat)
  if [ -z "$message" ]; then
    printf 'encrypt-message: empty message, aborting\n' >&2
    return 1
  fi

  out=${1:-}
  if [ -n "$out" ]; then
    if [ -e "$out" ] || [ -L "$out" ]; then
      printf 'encrypt-message: %s already exists, aborting\n' "$out" >&2
      return 1
    fi
    printf '%s\n' "$message" | gpg --armor --trust-model always --encrypt \
      --recipient "$fpr" --output "$out" || return 1
    printf 'Wrote %s\n' "$out" >&2
  else
    printf '%s\n' "$message" | gpg --armor --trust-model always --encrypt \
      --recipient "$fpr"
  fi
}

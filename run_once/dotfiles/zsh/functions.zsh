# ~/.zsh/functions.zsh
#
# Custom functions, moved out of ~/.zshrc unchanged.
# Remember: if a name here is also defined as an alias anywhere, run
# `unalias <name>` first or zsh will give a parse error.

# gitops-deploy's new function
gitops-hold()   { echo $(( $(date +%s) + ${1:-120} * 60 )) > /tmp/gitops_hold; echo "GitOps paused for ${1:-120} min"; }
gitops-resume() { rm -f /tmp/gitops_hold; echo "GitOps resumed"; }

# Adds a timestamp to terminal. Usage: stamp <command>
stamp() {
  "$@" | ts
}

# Copy files or stdin to the local clipboard via OSC 52 (SSH-friendly)
clipin() {
  emulate -L zsh
  setopt pipefail

  local encoded
  local source
  local has_stdin=0

  # Help
  if (( $# == 1 )) && [[ "$1" == -h || "$1" == --help ]]; then
    cat <<'EOF'
clipin - copy files or stdin to your local clipboard via OSC 52

Usage:
  clipin FILE [FILE ...]    Copy one or more files
  clipin < FILE             Copy redirected stdin
  COMMAND | clipin          Copy piped output
  clipin -                  Explicitly copy stdin

Options:
  -h, --help                Show this help
  --                        End option parsing (for filenames starting with -)

Examples:
  clipin notes.md
  clipin file1.txt file2.txt
  clipin < notes.md
  cat notes.md | clipin
  oracle pr main -a notes.md | clipin
  git diff --cached | clipin

Notes:
  - Multiple files are concatenated in argument order.
  - Without arguments, stdin must be piped or redirected.
  - Clipboard transfer uses OSC 52 through your active terminal.
  - Your terminal may impose clipboard size limits.
  - Inside tmux, set-clipboard must be enabled.
EOF
    return 0
  fi

  # Allow filenames beginning with -
  if (( $# > 0 )) && [[ "$1" == -- ]]; then
    shift
  fi

  # No arguments: read stdin if piped, otherwise show help.
  if (( $# == 0 )); then
    if [[ -t 0 ]]; then
      print -u2 -- "No input provided."
      clipin --help
      return 1
    fi

  else
    # Check whether stdin was explicitly included as a source.
    for source in "$@"; do
      [[ "$source" == "-" ]] && has_stdin=1
    done

    # Avoid silently ignoring piped stdin when filenames are supplied.
    if [[ ! -t 0 ]] && (( ! has_stdin )); then
      print -u2 -- "clipin: both filenames and piped stdin supplied."
      print -u2 -- "Use '-' as an argument to include stdin."
      return 2
    fi

    # Validate files before reading anything.
    for source in "$@"; do
      [[ "$source" == "-" ]] && continue

      if [[ ! -f "$source" || ! -r "$source" ]]; then
        print -u2 -- "clipin: not a readable file: $source"
        return 2
      fi
    done
  fi

  # OSC 52 needs an interactive terminal to receive the request.
  if [[ ! -w /dev/tty ]]; then
    print -u2 -- "clipin: no writable terminal available."
    return 1
  fi

  # Read input and encode it. GNU/macOS base64 output is normalized.
  if (( $# > 0 )); then
    encoded=$(command cat -- "$@" | command base64 | command tr -d '\n') || {
      print -u2 -- "clipin: failed to read or encode input."
      return 1
    }
  else
    encoded=$(command base64 | command tr -d '\n') || {
      print -u2 -- "clipin: failed to encode stdin."
      return 1
    }
  fi

  if [[ -z "$encoded" ]]; then
    print -u2 -- "clipin: input is empty; nothing copied."
    return 1
  fi

  # Send OSC 52 directly to the SSH terminal, not stdout.
  printf '\033]52;c;%s\a' "$encoded" > /dev/tty || {
    print -u2 -- "clipin: failed to send clipboard request."
    return 1
  }

  print -u2 -- "clipin: sent clipboard request."
}

# Readable Docker Status
#   dps                  one-off table
#   dps <regex>          only rows matching <regex> (case-insensitive, any column)
#   dps -w [secs] [re]   live view, refreshed every <secs> (default 0.5); Ctrl+C quits
# Problems show in red on a terminal: unhealthy, restarting, non-zero exits.
_dps_render() {
  emulate -L zsh
  local pattern=$1 color=$2 body out
  local R=$'\e[31m' Z=$'\e[0m'
  body=$(docker ps -a --format '{{.Names}}\t{{.Status}}\t{{.Image}}\t{{.Ports}}' 2>&1) \
    || { print -r -- "docker: $body"; return 1 }
  body=$(print -r -- "$body" \
    | sort -k1,1 \
    | awk -F'\t' -v OFS='\t' '{ sub(/^[^\/]*[.:][^\/]*\//, "", $3); print }' \
    | sed -E 's/, \[::\]:[0-9-]+->[0-9-]+\/(tcp|udp)//g; s/0\.0\.0\.0://g')
  [[ -n $pattern ]] && body=$(print -r -- "$body" | grep -iE -- "$pattern")
  out=$({ printf 'NAMES\tSTATUS\tIMAGE\tPORTS\n'; [[ -n $body ]] && print -r -- "$body" } | column -t -s $'\t')
  [[ -n $pattern && -z $body ]] && out+=$'\n(no rows match: '"$pattern)"
  if [[ $color == 1 ]]; then
    out=$(print -r -- "$out" | sed -E "s/(unhealthy|Restarting|Exited \([1-9][0-9]*\))/${R}&${Z}/g")
  fi
  print -r -- "$out"
}

dps() {
  emulate -L zsh
  zmodload zsh/datetime   # provides EPOCHREALTIME

  local watch=0 interval=0.5 pattern="" color=0 frame
  local nl=$'\n' el=$'\e[K'
  # declare loop variables up front (re-running `local` on a set var prints it in zsh)
  local -a lines out
  local offset=0 rows body total maxoff key status_txt
  local -F fetched=0 remain

  while (( $# )); do
    case $1 in
      -h|--help)
        print "usage: dps [-w [secs]] [regex]"
        print "  regex  show only matching rows (case-insensitive), e.g. dps unhealthy, dps 'exited|restart'"
        print "  -w [secs]  live view, default every 0.5s; j/k scroll, g/G top/bottom, q or Ctrl+C quit"
        return 0 ;;
      -w|--watch)
        watch=1
        if [[ ${2:-} == <->(.<->|) ]]; then interval=$2; shift; fi ;;
      *) pattern=$1 ;;
    esac
    shift
  done
  [[ -t 1 ]] && color=1

  if (( ! watch )); then
    _dps_render "$pattern" $color
    return
  fi

  {
    printf '\e[?1049h\e[?25l\e[?7l'
    while true; do
      # refetch only when the interval has elapsed
      if (( EPOCHREALTIME - fetched >= interval )); then
        frame=$(_dps_render "$pattern" $color)
        lines=("${(@f)frame}")
        fetched=$EPOCHREALTIME
      fi

      rows=$(( ${LINES:-$(tput lines)} - 1 ))   # reserve 1 row for the footer
      body=$(( rows - 1 ))                       # header row stays pinned
      (( body < 1 )) && body=1
      total=$(( ${#lines} - 1 ))                 # rows excluding header
      (( total < 0 )) && total=0
      maxoff=$(( total > body ? total - body : 0 ))
      (( offset > maxoff )) && offset=$maxoff
      (( offset < 0 )) && offset=0

      out=( "${lines[1]}" "${(@)lines[$(( 2 + offset )),$(( 1 + offset + body ))]}" )
      frame=${(F)out}

      status_txt=""
      (( maxoff > 0 )) && status_txt=" · rows $(( offset + 1 ))-$(( offset + body < total ? offset + body : total ))/$total (j/k)"

      printf '\e[H'
      print -r -- "${frame//$nl/$el$nl}$el"
      printf '\e[J\e[90m%s · every %ss%s%s · q to quit\e[0m\e[K' \
        "$(date +%T)" "$interval" "${pattern:+ · filter: $pattern}" "$status_txt"

      # wait only for the remaining part of the interval, or until a key arrives
      remain=$(( interval - (EPOCHREALTIME - fetched) ))
      (( remain < 0.01 )) && remain=0.01
      if read -rsk1 -t $remain key; then
        case $key in
          j) (( offset++ )) ;;
          k) (( offset-- )) ;;
          g) offset=0 ;;
          G) offset=$maxoff ;;
          q) break ;;
        esac
      fi
    done
  } always {
    printf '\e[?7h\e[?25h\e[?1049l'
  }
}

# VeraCrypt mount and unmount
vc-mount() { sudo veracrypt --text --pim=0 --keyfiles="" --protect-hidden=no "$1" "$2" }
vc-umount() { sudo veracrypt --text --dismount "$1" }

# Universal Archive Extractor
extract() {
    emulate -L zsh
    setopt extended_glob glob_dots

    (( $# )) || { print -u2 "Usage: extract <archive> [archive...]"; return 1 }

    # Longest first, so tar.gz is matched before gz
    local -a exts=(tar.gz tar.bz2 tar.xz tar.zst tar.lz4 tar.z tgz tbz2 txz tzst tar
                   zip jar apk war rar 7z gz bz2 xz zst lz4 z)
    local f rc=0 base lc e ext name outdir dest tmp st
    local -a top

    for f in "$@"; do
        if [[ ! -f $f ]]; then
            print -u2 "extract: '$f' is not a file"; rc=1; continue
        fi

        # Work out the extension (case-insensitive) and the output name
        base=${f:t} lc=${(L)f:t} ext=""
        for e in $exts; do
            [[ $lc == *.$e ]] && { ext=$e; break }
        done
        if [[ -z $ext ]]; then
            print -u2 "extract: '$f' has an unsupported extension"; rc=1; continue
        fi
        name=${base:0:$(( ${#base} - ${#ext} - 1 ))}
        [[ -n $name ]] || name=extracted

        # Output goes next to the archive (set outdir=. on the next line to use the current dir)
        outdir=${f:h}
        [[ $outdir == . ]] && dest=$name || dest=$outdir/$name

        if [[ -e $dest ]]; then
            print -u2 "extract: '$dest' already exists, skipping '$f'"; rc=1; continue
        fi

        # Extract into a scratch dir first, so a failure never leaves junk behind
        tmp=$outdir/.extract.$$.$RANDOM
        mkdir -- "$tmp" || { rc=1; continue }

        case $ext in
            tar.*|tgz|tbz2|txz|tzst|tar) tar -xf "$f" -C "$tmp" ;;
            zip|jar|apk|war)             unzip -q -- "$f" -d "$tmp" ;;
            rar)                         unrar x -inul -- "$f" "$tmp/" ;;
            7z)                          7z x -bso0 -bsp0 -o"$tmp" -- "$f" ;;
            gz)                          gunzip  -c -- "$f" > "$tmp/$name" ;;
            bz2)                         bunzip2 -c -- "$f" > "$tmp/$name" ;;
            xz)                          xz  -dc -- "$f" > "$tmp/$name" ;;
            zst)                         zstd -dqc -- "$f" > "$tmp/$name" ;;
            lz4)                         lz4 -dc -- "$f" > "$tmp/$name" ;;
            z)                           uncompress -c -- "$f" > "$tmp/$name" ;;
        esac
        st=$?

        if (( st != 0 )); then
            rm -rf -- "$tmp"
            print -u2 "extract: failed to extract '$f'"; rc=1; continue
        fi

        # One top-level folder inside? Use it directly instead of name/name/
        top=( "$tmp"/*(N) )
        if (( ${#top} == 1 )) && [[ -d ${top[1]} && ! -L ${top[1]} ]]; then
            mv -- "${top[1]}" "$dest" && rmdir -- "$tmp"
        else
            mv -- "$tmp" "$dest"
        fi
        print "Extracted '$f' -> '$dest/'"
    done
    return $rc
}

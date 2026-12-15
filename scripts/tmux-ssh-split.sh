#!/usr/bin/env bash

usage() {
  echo "Usage: $(basename "$0") ARGS"
  echo
  echo "Arguments:"
  echo "  -v|-h       Vertical or horizontal split"
  echo "  --fail      Error out if there is no SSH session in the current pane"
  echo "  --verbose   Display a message when spawning a new SSH session/pane"
  echo "  --no-shell  Don't spawn a shell after the SSH command"
  echo "  -c DIR      Set start directory for pane"
}

is_linux() {
  local os
  os=$(uname -s)
  [[ "$(tr '[:upper:]' '[:lower:]' <<< "$os")" == "linux" ]]
}

is_macos() {
  local os
  os=$(uname -s)
  [[ "$(tr '[:upper:]' '[:lower:]' <<< "$os")" == "darwin" ]]
}

get_current_pane_info() {
  tmux display -p '#{pane_id} #{pane_pid}'
}

get_current_pane_id() {
  get_current_pane_info | awk '{ print $1 }'
}

get_pane_pid_from_pane_id() {
  tmux list-panes -F "#{pane_id} #{pane_pid}" | awk "/^$1 / { print \$2}"
}

get_tmux_option() {
  tmux show-option -gqv "$1"
}

is_ignored_value() {
  local value="$1"
  local option="$2"
  local ignored_values
  local -a ignored_patterns
  local ignored_pattern

  ignored_values="$(get_tmux_option "$option")"
  if [[ -z "$ignored_values" ]]
  then
    return 1
  fi

  # Support both comma-separated and whitespace-separated patterns.
  ignored_values="${ignored_values//,/ }"
  read -r -a ignored_patterns <<< "$ignored_values"

  for ignored_pattern in "${ignored_patterns[@]}"
  do
    # shellcheck disable=SC2053
    if [[ "$value" == $ignored_pattern ]]
    then
      return 0
    fi
  done

  return 1
}

is_ignored_ssh_host() {
  is_ignored_value "$1" @ssh-split-ignore-hosts
}

__is_ssh_option() {
  # This returns a shift index
  # 0: Don't shift (this is either the hostname, or part of the command)
  # 1: shift 1 (option-less flags)
  # 2: shift 2 (flags with mandatory options)
  case "$1" in
    autossh|ssh|mosh)
      echo "1"
      ;;
    # Option-less flags (can be combined - hence the "*")
    -4*|-6*|-A*|-a*|-C*|-f*|-G*|-g*|-K*|-k*|-M*|-N*|-n*|-q*|-s*|-T*|-t*|-v*|-V*|-X*|-x*|-Y*|-y*|--)
      echo "1"
      ;;
    # Flags with options
    -B|-b|-c|-D|-E|-e|-F|-I|-i|-J|-L|-l|-m|-O|-o|-p|-Q|-R|-S|-W|-w)
      echo "2"
      ;;
    # Unknown flags
    -*)
      echo "Unknown flag: $1" >&2
      return 9
      ;;
    # Command
    *)
      return 1
      ;;
  esac
}

is_ssh_command() {
  grep -qE '^[^ ]*(ssh|autossh) ' <<< "$1"
}

is_mosh_command() {
  grep -qE '^[^ ]*(mosh|mosh-client) ' <<< "$1"
}

is_ssh_or_mosh_command() {
  # Filter out invalid commands
  if ! command -v -- "$(cut -d' ' -f1 <<< "$1")" &>/dev/null
  then
    return 1
  fi

  # Filter out git/sftp commands
  if ! grep -vqE "git-(upload|receive|send)-pack|sftp" <<< "$1"
  then
    return 1
  fi

  is_ssh_command "$1" || is_mosh_command "$1"
}

strip_command() {
  local pid cmd
  read -r pid cmd <<< "$*"

  # Return immediately if not processing an SSH command
  is_ssh_command "$cmd" || return 1

  if is_linux && [[ -r /proc/${pid}/cmdline ]]
  then
    # cmdline is null-separated
    mapfile -d '' -t cmd < "/proc/${pid}/cmdline"
  fi

  set -- "${cmd[@]}"

  local og_args=("$@")
  local res=()
  local shift_num
  local host_index=0

  while [[ -n "$*" ]]
  do
    if ! shift_num=$(__is_ssh_option "$1")
    then
      # Stop processing args if we hit a command
      break
    fi

    # Advance host index (we didn't process that arg yet)
    host_index=$(( host_index + shift_num ))

    [[ -n "$shift_num" ]] || continue
    shift "$shift_num"
  done

  local ssh_hostname="${og_args[${host_index}]}"

  if [[ -n "$1" ]]
  then
    # Shift host
    shift
  fi

  # Save remaining args
  local post_host_args=("$@")
  local post_index=0
  res=("${og_args[@]::${host_index}}")

  # Process args that follow the hostname
  while [[ -n "$*" ]]
  do
    if ! shift_num=$(__is_ssh_option "$1")
    then
      # Stop processing args if we hit a command
      break
    fi

    [[ -n "$shift_num" ]] || continue
    # Add SSH option (+ arg) to the end of the res array. This will end up
    # *before* the hostname in what's printed to stdout at the end.
    res+=("${post_host_args[@]:${post_index}:${shift_num}}")
    post_index=$(( post_index + shift_num ))
    shift "$shift_num"
  done

  # Echo result back and append host
  if [[ -n "${res[*]}" ]]
  then
    printf '%q ' "${res[@]}" "$ssh_hostname"
    # Alternative (bashism)
    # echo "${res[*]@Q} $ssh_hostname"
  fi
}

inject_ssh_env() {
  local ssh_command="$1"

  if is_ssh_command "$ssh_command"
  then
    # Insert -o SendEnv=TMUX_SSH_SPLIT right after the ssh command
    # This regex-based approach works reliably with /proc/pid/cmdline data
    # where argument boundaries are preserved even for options with spaces
    # shellcheck disable=SC2001
    sed 's/\(ssh\)\([[:space:]]\|$\)/\1 -o SendEnv=TMUX_SSH_SPLIT\2/' <<< "$ssh_command"
    return $?
  fi

  if is_mosh_command "$ssh_command"
  then
    # shellcheck disable=SC2001
    sed "s#mosh#mosh --ssh='ssh -o SendEnv=TMUX_SSH_SPLIT'#" <<< "$ssh_command"
    return $?
  fi

  return 1
}

# Recognize the option we generated so a split of a split uses the original
# invocation, including any RemoteCommand supplied by the user with -o.
SSH_CWD_OVERRIDE='RemoteCommand=: tmux-ssh-split-cwd-v1; '

parse_openssh_command() {
  local pid="$1" command="$2"
  local -a args
  local arg flag value
  local end_options=

  if [[ -r "/proc/${pid}/cmdline" ]]
  then
    mapfile -d '' -t args < "/proc/${pid}/cmdline"
  elif [[ "$command" =~ ^[^[:space:]]+[[:space:]][[:alnum:]_@./:-]+$ ]]
  then
    # ps does not preserve argument boundaries. Only use it for a simple host.
    read -r -a args <<< "$command"
  else
    return 1
  fi

  [[ "${args[0]##*/}" == ssh ]] || return 1
  SSH_BINARY="${args[0]}"
  SSH_OPTIONS=()
  SSH_DESTINATION=
  set -- "${args[@]:1}"

  while (( $# ))
  do
    arg="$1"
    shift
    if [[ -z "$end_options" && "$arg" == -- ]]
    then
      end_options=1
      [[ -z "$SSH_DESTINATION" ]] && continue
      break
    elif [[ -z "$end_options" && "$arg" == -?* ]]
    then
      # OpenSSH accepts grouped flags and attached option values.
      arg="${arg#-}"
      while [[ -n "$arg" ]]
      do
        flag="${arg:0:1}"
        arg="${arg:1}"
        case "$flag" in
          B|b|c|D|E|e|F|I|i|J|L|l|m|O|o|p|P|Q|R|S|W|w)
            if [[ -n "$arg" ]]
            then
              value="$arg"
            else
              (( $# )) || return 1
              value="$1"
              shift
            fi
            if [[ "$flag" != o || "$value" != "$SSH_CWD_OVERRIDE"* ]]
            then
              SSH_OPTIONS+=("-$flag" "$value")
            fi
            break
            ;;
          4|6|A|a|C|f|G|g|K|k|M|N|n|q|s|T|t|V|v|X|x|Y|y|Z)
            SSH_OPTIONS+=("-$flag")
            ;;
          *) return 1 ;;
        esac
      done
    elif [[ -z "$SSH_DESTINATION" ]]
    then
      SSH_DESTINATION="$arg"
    else
      set -- "$arg" "$@"
      break
    fi
  done

  SSH_REMOTE_ARGS=("$@")
  [[ -n "$SSH_DESTINATION" ]]
}

quote_shell_arg() {
  printf "'%s'" "${1//\'/\'\\\'\'}"
}

quote_remote_dir() {
  # shellcheck disable=SC2016 # Expand HOME on the remote host.
  case "$1" in
    '$HOME') printf '"$HOME"' ;;
    '$HOME/'*) printf '"$HOME"%s' "$(quote_shell_arg "${1#\$HOME}")" ;;
    *) quote_shell_arg "$1" ;;
  esac
}

remote_cd_command() {
  local cwd="$1" parent="${1%/*}"
  printf 'cd %s 2>/dev/null' "$(quote_remote_dir "$cwd")"
  if [[ -n "$parent" && "$parent" != "$cwd" ]]
  then
    printf ' || cd %s' "$(quote_remote_dir "$parent")"
  fi
}

get_openssh_remote_command() {
  local -a options=("${SSH_OPTIONS[@]}")
  local i config command
  local newline_marker="__tmux_ssh_split_newline_${BASHPID}_${RANDOM}__"

  # ssh -G emits a line per setting. Keep embedded newlines in a CLI
  # RemoteCommand distinguishable from the following settings in its output.
  for (( i = 0; i < ${#options[@]}; i++ ))
  do
    case "${options[i]}" in
      -o)
        (( ++i ))
        if [[ "${options[i],,}" =~ ^[[:blank:]]*remotecommand[=[:blank:]] ]]
        then
          options[i]="${options[i]//$'\n'/$newline_marker}"
        fi
        ;;
      -[BbcDEeFIiJLlmOpPQRSWw]) (( ++i )) ;;
    esac
  done

  config="$("$SSH_BINARY" -G "${options[@]}" -- "$SSH_DESTINATION" </dev/null 2>/dev/null)" || return 1
  command="$(sed -n 's/^remotecommand //p' <<< "$config")"
  [[ "$command" != *$'\n'* ]] || return 1
  printf '%s' "${command//$newline_marker/$'\n'}"
}

build_openssh_split() {
  local -a override=()
  local cwd cd_command remote_command

  # Positional commands are removed only when --strip-cmd is enabled.
  if [[ -n "$KEEP_REMOTE_CWD" ]] && (( ${#SSH_REMOTE_ARGS[@]} == 0 )) &&
    cwd="$(get_remote_path)" && [[ -n "$cwd" ]]
  then
    if remote_command="$(get_openssh_remote_command)"
    then
      SSH_SPLIT_CWD="$cwd"
      cd_command="$(remote_cd_command "$cwd")"

      if [[ -n "$remote_command" && "${remote_command,,}" != none ]]
      then
        remote_command="$cd_command; $remote_command"
        # ssh -G already expanded the command's tokens. Escape every percent
        # before passing the combined command through OpenSSH a second time.
        override=(-o "$SSH_CWD_OVERRIDE${remote_command//%/%%}")
      else
        override=(-t)
        SSH_REMOTE_ARGS=("$cd_command; exec \${SHELL:-/usr/bin/env sh} -l")
      fi
    else
      echo "Could not resolve SSH configuration; opening the original session" >&2
    fi
  fi

  if [[ -z "$NO_ENV" ]]
  then
    override=(-o SendEnv=TMUX_SSH_SPLIT "${override[@]}")
  fi
  START_ARGS=("$SSH_BINARY" "${override[@]}" "${SSH_OPTIONS[@]}" -- "$SSH_DESTINATION" "${SSH_REMOTE_ARGS[@]}")
}

inject_remote_cwd() {
  local ssh_command="$1"
  local ssh_cwd

  if ! ssh_cwd="$(get_remote_path)" || [[ -z "$ssh_cwd" ]]
  then
    echo "Failed to extract remote cwd from PS1" >&2
    echo "$ssh_command"
    return 0
  fi

  local remote_command
  remote_command="$(remote_cd_command "$ssh_cwd"); exec \${SHELL:-/usr/bin/env sh} -l"

  if is_mosh_command "$ssh_command"
  then
    ssh_command="$ssh_command -- sh -c $(quote_shell_arg "$remote_command")"
  else
    ssh_command="$ssh_command -t $(quote_shell_arg "$remote_command")"
  fi

  echo "$ssh_command"
}

extract_ssh_host() {
  # Re-set the args in case the whole command is passed through "$1"
  if [[ "$#" -eq 1 ]]
  then
    # Use eval to properly handle quoted arguments with spaces
    # shellcheck disable=2086
    eval "set -- $1"
  fi
  shift  # shift the command (ssh)

  local shift_num

  while [[ -n "$*" ]]
  do
    if ! shift_num=$(__is_ssh_option "$1")
    then
      break
    fi

    [[ -n "$shift_num" ]] || continue
    shift "$shift_num"
  done

  if [[ -n "$1" ]]
  then
    echo "$1"
    return
  fi

  return 1
}

# FIXME This might not be the most reliable host extraction
extract_mosh_host() {
  sed -nE 's/.*mosh-client -# ([^[:space:]]+)[[:space:]]+.*/\1/p' <<< "$1"
}

get_child_cmds() {
  local ppid="$1"

  # macOS
  if is_macos
  then
    # Untested, contributed by @liuruibin
    # https://github.com/pschmitt/tmux-ssh-split/pull/6
    # NOTE Shouldn't we use "ps a" here?
    # shellcheck disable=SC2009
    ps -o ppid=,pid=,command= | \
      awk '/^[[:space:]]*'"${ppid}"'[[:space:]]+/ { $1=""; print $0 }'
    return "$?"
  fi

  # Linux
  ps -o pid=,command= -g "$ppid"
}

# $1 is optional, disable 2120
# shellcheck disable=2120
get_ssh_command() {
  local pane_id
  local pane_pid

  pane_id="${1:-$(get_current_pane_id)}"
  pane_pid="$(get_pane_pid_from_pane_id "$pane_id")"

  if [[ -z "$pane_pid" ]]
  then
    echo "Could not determine pane PID" >&2
    return 3
  fi

  local host
  # For debugging you can set the pane PID manually here
  # to list tmux pane pids run: $ tmux list-panes -F '#{pane_pid}'
  # pane_pid="1722114"
  local child_pid child_cmd
  get_child_cmds "$pane_pid" | while read -r child_pid child_cmd
  do
    # Skip non-ssh commands
    is_ssh_or_mosh_command "$child_cmd" || continue

    # Filter out "ssh -W"
    grep -qE "ssh.*[[:space:]]+-W[[:space:]]+" <<< "$child_cmd" && continue

    # mosh is a special case, the child command will look like this:
    # mosh-client -# hostname | 192.168.69.42 60001
    if is_mosh_command "$child_cmd"
    then
      host="$(extract_mosh_host "$child_cmd")"

      if [[ -z "$host" ]]
      then
        echo "Could not extract hostname from mosh command: $child_cmd" >&2
        continue
      fi

      child_cmd="LC_ALL=${LC_ALL:-en_US.UTF-8} mosh $host"
    fi

    echo "$child_pid $child_cmd"
    return 0
  done

  return 1
}

get_remote_cwd() {
  # PROBABLY WON'T EVER WORK
  # To get the current paths on the remote server one can run the following:
  # 1. In the SSH session, grab the TTY:
  #   $ echo ${SSH_TTY#/dev/}
  # 2. To get the CWD:
  #   $ readlink -f /proc/$(ps -o pid= -t $SSH_TTY_FROM_ABOVE | head -1)/cwd

  # Alternative:
  # for pid in $(pgrep -P "$(pgrep -a sshd | grep -- "${SSH_TTY##/dev/}" | awk '{ print $1; exit }')"); do readlink -f /proc/$pid/cwd; done

  echo "Not implemented yet!" >&2
  return 1
}

guess_remote_shell() {
  if [[ "$#" -eq 1 ]]
  then
    # Use eval to properly handle quoted arguments with spaces
    # This is needed to preserve arguments like -o "ProxyCommand ssh -q user@jump nc %h %p"
    # shellcheck disable=2086
    eval "set -- $1"
  fi

  is_ssh_or_mosh_command "$@" && shift
  ssh "$@" 'echo $SHELL'
}

# Below requires vte shell integration aka osc7
get_pane_path_osc7() {
  # pane_path returns "file://myhost/home/pschmitt" where myhost is the
  # hostname and the rest the path
  local data
  data="$(tmux display -pF '#{pane_path}')"
  local local_host="${HOSTNAME:-$(hostname)}"

  local host path
  read -r host path <<< "$(sed -nE 's#file://([^/]*)(/.*)#\1 \2#p' <<< "$data")"

  # Only return the path if the host is not the local one
  # This is to avoid returning the local path when the remote shell does
  # not support OSC7
  if [[ "$host" == "$local_host" ]]
  then
    return 1
  fi

  # OSC 7 reports a file URI, so spaces and other characters may be encoded.
  local decoded='' byte hex
  while [[ "$path" =~ ^([^%]*)%([[:xdigit:]]{2})(.*)$ ]]
  do
    decoded+="${BASH_REMATCH[1]}"
    hex="${BASH_REMATCH[2]}"
    path="${BASH_REMATCH[3]}"
    [[ "$hex" != 00 ]] || return 1
    printf -v byte '%b' "\\x$hex"
    decoded+="$byte"
  done
  printf '%s\n' "$decoded$path"
}

get_remote_path() {
  local remote_path
  remote_path="$(get_pane_path_osc7)"

  if [[ -n "$remote_path" ]]
  then
    echo "$remote_path"
    return 0
  fi

  # Fall back to ps1 extraction
  echo "Failed to determine remote path using OSC7, falling back to PS1 extraction" >&2
  extract_path_from_ps1
}

extract_path_from_ps1() {
  local line
  line=$(tmux capture-pane -p | sed '/^$/d' | tail -1)

  # Search for zsh hash dirs (eg: ~zsh/bin)
  local match
  if match=$(grep -m 1 -oE '~[^[:space:]]+' <<< "$line")
  then
    # Remove trailing '$' or '#' (bash prompt char) and ']'
    # shellcheck disable=2001
    match=$(sed 's|[]$#/]*$||' <<< "${match}")

    # shellcheck disable=2088
    if [[ "$match" == '~' ]]
    then
      echo "Current dir seems to be '~', ignoring since it probably the default anyway" >&2
      return 0
    fi

    # Replace ~ with $HOME to avoid "No such file or directory" errors.
    # https://github.com/pschmitt/tmux-ssh-split/issues/16
    echo -n "${match/\~/\$HOME}"
    return 0
  fi

  # Search for paths
  if match=$(grep -m 1 -o '/[^ ]*' <<< "$line")
  then
    # 1. Remove trailing '$', '#', ']', and ' '(space)
    #    https://github.com/pschmitt/tmux-ssh-split/issues/17
    # 2. Remove quotes (eg: ' or ")
    sed -E -e 's/[]$# ]+$//' -e "s/['\"]//g" <<< "${match}"
    return
  fi

  echo "Failed to extract path from PS1" >&2
  return 1
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]
then
  while [[ -n "$*" ]]
  do
    case "$1" in
      help|h|--help)
        usage
        exit 0
        ;;
      --debug|-D)
        DEBUG=1
        shift
        ;;
      -h|-v)
        SPLIT_ARGS+=("$1")
        shift
        ;;
      -w|--window)
        WINDOW=1
        shift
        ;;
      -r|--respawn)
        RESPAWN=1
        shift
        ;;
      -c)
        if [[ -z "$2" ]]
        then
          echo "Missing start directory" >&2
          usage >&2
          exit 2
        fi
        # Only set start dir if it still exists
        if [[ -d "$2" ]]
        then
          SPLIT_ARGS+=(-c "$2")
        fi
        shift 2
        ;;
      --keep-remote-cwd)
        KEEP_REMOTE_CWD=1
        shift
        ;;
      --fail)
        FAIL=1
        shift
        ;;
      --no-shell|--noshell|-n)
        NO_SHELL=1
        shift
        ;;
      --no-env|--noenv)
        NO_ENV=1
        shift
        ;;
      --verbose|-V)
        VERBOSE=1
        shift
        ;;
      --strip-cmd|--strip|-s)
        STRIP_CMD=1
        shift
        ;;
      -*)
        usage >&2
        exit 2
        ;;
    esac
  done

  if [[ -n "$DEBUG" ]]
  then
    set -x

    # Write debug output to file if not running in a terminal
    if [[ ! -t 0 ]]
    then
      exec >> "${TMPDIR:-/tmp}/tmux-ssh-split.log"
      exec 2>&1
    fi
  fi

  if [[ -z "$NO_ENV" ]]
  then
    SPLIT_ARGS+=(-e "TMUX_SSH_SPLIT=1")
  fi

  current_program="$(tmux display -p '#{pane_current_command}')"
  if is_ignored_value "$current_program" @ssh-split-ignore-programs
  then
    FORCE_REGULAR_SPLIT=1
    SSH_COMMAND_PID=""
    SSH_COMMAND=""
  else
    read -r SSH_COMMAND_PID SSH_COMMAND <<< "$(get_ssh_command)"
  fi

  if [[ -n "$SSH_COMMAND" ]]
  then
    if [[ -n "$KEEP_REMOTE_CWD" || "$SSH_COMMAND" == *"$SSH_CWD_OVERRIDE"* ]] &&
      parse_openssh_command "$SSH_COMMAND_PID" "$SSH_COMMAND"
    then
      OPENSSH_PARSED=1
      SSH_HOST="$SSH_DESTINATION"
      [[ -z "$STRIP_CMD" ]] || SSH_REMOTE_ARGS=()
    else
      if [[ -n "$STRIP_CMD" ]]
      then
        SSH_COMMAND_STRIPPED="$(strip_command "$SSH_COMMAND_PID" "$SSH_COMMAND")"

        if [[ -z "$SSH_COMMAND_STRIPPED" ]]
        then
          echo "Could not strip command: $SSH_COMMAND" >&2
        else
          SSH_COMMAND="$SSH_COMMAND_STRIPPED"
        fi
      fi
      SSH_HOST="$(extract_ssh_host "$SSH_COMMAND")"
    fi

    SSH_HOST="${SSH_HOST##*@}"
    if [[ -n "$SSH_HOST" ]] && is_ignored_ssh_host "$SSH_HOST"
    then
      FORCE_REGULAR_SPLIT=1
      SSH_COMMAND=""
    fi
  fi

  if [[ -z "$SSH_COMMAND" ]]
  then
    if [[ -n "$FAIL" && -z "$FORCE_REGULAR_SPLIT" ]]
    then
      tmux display "Error: current pane seems to not be running SSH..."
      echo "Could not determine SSH command" >&2
      exit 1
    fi

    if [[ -n "$WINDOW" ]]
    then
      # remove -h and -v from split args
      SPLIT_ARGS=("${SPLIT_ARGS[@]/-h}")
      SPLIT_ARGS=("${SPLIT_ARGS[@]/-v}")

      tmux new-window "${SPLIT_ARGS[@]}"
    elif [[ -n "$RESPAWN" ]]
    then
      tmux respawn-pane -k "${SPLIT_ARGS[@]}"
    else
      tmux split "${SPLIT_ARGS[@]}"
    fi

    exit 0
  fi

  DEFAULT_SHELL="$(get_tmux_option default-shell)"
  DEFAULT_SHELL="${DEFAULT_SHELL:-/bin/sh}"
  if [[ -n "$OPENSSH_PARSED" ]]
  then
    build_openssh_split
  else
    if [[ -n "$KEEP_REMOTE_CWD" ]]
    then
      if [[ "$SSH_COMMAND" =~ ^([^[:space:]]*/)?ssh[[:space:]] ]]
      then
        echo "Could not read SSH arguments; opening the original session" >&2
      else
        SSH_COMMAND="$(inject_remote_cwd "$SSH_COMMAND")"
      fi
    fi
    if [[ -z "$NO_ENV" ]]
    then
      SSH_COMMAND="$(inject_ssh_env "$SSH_COMMAND")"
    fi
    START_ARGS=("$DEFAULT_SHELL" -c "$SSH_COMMAND")
  fi

  BANNER=
  if [[ -n "$VERBOSE" ]]
  then
    BANNER="Running ${SSH_COMMAND%%[[:space:]]*} ${SSH_DESTINATION:-$SSH_HOST}"
    if [[ -n "$SSH_SPLIT_CWD" ]]
    then
      BANNER+=" (remote directory ${SSH_SPLIT_CWD/#\$HOME/\~})"
    fi
  fi

  FALLBACK_SHELL=
  [[ -n "$NO_SHELL" ]] || FALLBACK_SHELL="$DEFAULT_SHELL"
  if [[ -n "$BANNER" || -n "$FALLBACK_SHELL" ]]
  then
    # shellcheck disable=SC2016 # The pane wrapper expands its own arguments.
    START_ARGS=(/bin/sh -c '
      banner=$1
      fallback=$2
      shift 2
      if [ -n "$banner" ]; then printf "%s\n" "$banner"; fi
      if [ -z "$fallback" ]; then exec "$@"; fi
      trap '\''exec "$fallback"'\'' EXIT
      trap '\''exit 130'\'' INT
      "$@"
    ' tmux-ssh-split "$BANNER" "$FALLBACK_SHELL" "${START_ARGS[@]}")
  fi

  if [[ -n "$WINDOW" ]]
  then
    # remove -h and -v from split args
    SPLIT_ARGS=("${SPLIT_ARGS[@]/-h}")
    SPLIT_ARGS=("${SPLIT_ARGS[@]/-v}")

    tmux new-window "${SPLIT_ARGS[@]}" "${START_ARGS[@]}"
  elif [[ -n "$RESPAWN" ]]
  then
    tmux respawn-pane -k "${SPLIT_ARGS[@]}" "${START_ARGS[@]}"
  else
    tmux split "${SPLIT_ARGS[@]}" "${START_ARGS[@]}"
  fi
fi

# vim: set ft=bash et ts=2 sw=2 :
